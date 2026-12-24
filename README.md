# GPU cost optimisation on Kubernetes

This repo runs two Ollama models (llama2 and mistral) on one NVIDIA T4 on an EKS Spot node, and shares the GPU in two ways through the NVIDIA device plugin: CUDA time-slicing and CUDA MPS. In one recorded run of each, time-slicing used 13947 MiB of the T4's 15360 MiB at 93 to 94% utilisation, and MPS used 6481 MiB at 18 to 39%, most likely because `replicas: 4` under MPS caps each pod at a quarter of the GPU.

| Mode | GPU memory used | GPU utilisation while a model was answering | Source recording |
| --- | --- | --- | --- |
| Time-slicing, `replicas: 4` | 13947 MiB of 15360 MiB (two Ollama processes: 8362 MiB and 5582 MiB) | 93 to 94% | [gpu-time-slicing.gif](resources/images/gpu-time-slicing.gif) and [zellij.png](resources/images/zellij.png), 25 Feb 2025 |
| MPS, `replicas: 4` | 6481 MiB of 15360 MiB (two Ollama processes: 3206 MiB and 3246 MiB) | 18 to 39% | [gpu-mps.gif](resources/images/gpu-mps.gif), 26 Feb 2025 |

![Two nvidia-smi outputs side by side for a Tesla T4. Left, time-slicing: 13947 MiB of 15360 MiB in use, 94% utilisation, two ollama processes at 8362 MiB and 5582 MiB. Right, MPS: 6481 MiB of 15360 MiB in use, 30% utilisation, an nvidia-cuda-mps-server process and two ollama processes at 3206 MiB and 3246 MiB.](resources/images/time-slicing-vs-mps-nvidia-smi.png)

*nvidia-smi on a Tesla T4 (g4dn.xlarge Spot node on EKS) with llama2 and mistral loaded. Left: time-slicing, 25 Feb 2025. Right: one frame of the MPS recording, 26 Feb 2025. The outlines mark the figures quoted above.*

What these numbers are, and what they are not:

- They come from one run of each mode, on different days. They were read frame by frame from the recordings in `resources/images/`. There are no logs.
- Nothing was timed. This repo makes no claim about which mode answers faster.
- The MPS run is not a like-for-like comparison. See [what the recordings show](#time-slicing-and-mps-what-the-recordings-show).

## What is in this repo

- `cuda/`: Helm values for the NVIDIA device plugin, one file per sharing mode.
- `ollama/`: Helm values for the two Ollama releases.
- `ollama_chat.py`: makes the two models reply to each other, so both use the GPU.
- `gpu-monitor.sh`: opens an SSM session on the GPU node and runs `watch -n 1 nvidia-smi`.
- `resources/zellij/`: the terminal layout used for the recordings. See [layout.md](resources/zellij/layout.md).
- `cleanup.md`: teardown steps.

## Architecture

```mermaid
flowchart TB
    laptop["Laptop<br/>ollama_chat.py<br/>two kubectl port-forward sessions"]

    subgraph eks["EKS cluster: ollama-cluster"]
        subgraph cpu["Node group cpu-system-nodes: t3.medium, On-Demand"]
            sys["Pods with no GPU toleration<br/>CoreDNS, node-feature-discovery master"]
        end

        subgraph gpu["Node group gpu-spot-nodes: g4dn.xlarge, Spot, taint nvidia.com/gpu=present:NoSchedule"]
            plugin["NVIDIA device plugin, Helm chart 0.17.0<br/>sharing config: timeSlicing or mps, replicas: 4<br/>advertises 4 x nvidia.com/gpu"]
            o1["Pod ollama-1, model llama2<br/>limit nvidia.com/gpu: 1"]
            o2["Pod ollama-2, model mistral<br/>limit nvidia.com/gpu: 1"]
            t4["1 x NVIDIA Tesla T4, 15360 MiB"]
        end
    end

    laptop -- "localhost:11434 to svc/ollama-1" --> o1
    laptop -- "localhost:11435 to svc/ollama-2" --> o2
    plugin -- "one shared replica" --> o1
    plugin -- "one shared replica" --> o2
    o1 --> t4
    o2 --> t4
```

The GPU node group uses Spot capacity. AWS says Spot Instances are available at up to a 90% discount compared to On-Demand prices ([Amazon EC2 Spot Instances](https://aws.amazon.com/ec2/spot/)). That figure is AWS's stated ceiling, not a result from this repo. The price paid for these runs was not recorded.

## Setup

These are the commands used for the recordings in February 2025. They have not been re-run since. Amazon EKS stopped publishing Amazon Linux 2 AMIs on 26 November 2025, and Kubernetes 1.32 was the last version with AL2 AMIs ([AWS FAQ](https://docs.aws.amazon.com/eks/latest/userguide/eks-ami-deprecation-faqs.html)). A new run needs a current Kubernetes version and a current GPU AMI type in steps 2 to 4 below. That change has not been tested here.

You need the AWS CLI, `kubectl`, `helm` and Python 3. `gpu-monitor.sh` also needs the Session Manager plugin for the AWS CLI. The commands assume two IAM roles already exist in the account: `EKSClusterRole` for the cluster and `EKSNodeRole` for the nodes. This repo does not create them.

### 1. Provision the cluster and nodes

#### Step 1: Set the environment variables

Replace the placeholders with your own values:

```sh
export AWS_ACCOUNT_ID="<aws-account-id>"
export SUBNET_IDS="<subnet-id-1>,<subnet-id-2>"
export SECURITY_GROUP_IDS="<security-group-id>"
export AWS_REGION="eu-west-1"
```

- **SUBNET_IDS**: the subnets for the EKS cluster. They must be in a VPC with internet connectivity or the private network access that EKS needs.
- **SECURITY_GROUP_IDS**: the security groups that control traffic to the cluster. They must allow Kubernetes communication and node access.

#### Step 2: Create the EKS cluster

```sh
aws eks create-cluster --name ollama-cluster \
  --role-arn arn:aws:iam::${AWS_ACCOUNT_ID}:role/EKSClusterRole \
  --resources-vpc-config subnetIds=${SUBNET_IDS},securityGroupIds=${SECURITY_GROUP_IDS} \
  --kubernetes-version 1.32 \
  --region ${AWS_REGION}
```

When the cluster is active, point `kubectl` and `helm` at it:

```sh
aws eks update-kubeconfig --name ollama-cluster --region ${AWS_REGION}
```

#### Step 3: Create a CPU node group for system pods

```sh
aws eks create-nodegroup \
  --cluster-name ollama-cluster \
  --nodegroup-name cpu-system-nodes \
  --capacity-type ON_DEMAND \
  --instance-types t3.medium \
  --ami-type AL2_x86_64 \
  --scaling-config minSize=1,maxSize=3,desiredSize=1 \
  --node-role arn:aws:iam::${AWS_ACCOUNT_ID}:role/EKSNodeRole \
  --subnets ${SUBNET_IDS//,/ } \
  --region ${AWS_REGION} \
  --labels node-type=cpu,system=true
```

The labels `node-type=cpu` and `system=true` mark this group as the place for pods that do not need a GPU.

#### Step 4: Create the GPU Spot node group

```sh
aws eks create-nodegroup \
  --cluster-name ollama-cluster \
  --nodegroup-name gpu-spot-nodes \
  --capacity-type SPOT \
  --instance-types g4dn.xlarge \
  --ami-type AL2_x86_64_GPU \
  --scaling-config minSize=0,maxSize=1,desiredSize=1 \
  --node-role arn:aws:iam::${AWS_ACCOUNT_ID}:role/EKSNodeRole \
  --subnets  ${SUBNET_IDS//,/ } \
  --region ${AWS_REGION} \
  --labels node-type=gpu \
  --taints key=nvidia.com/gpu,value=present,effect=NO_SCHEDULE
```

- **`--capacity-type SPOT`**: Spot capacity costs less than On-Demand, but AWS can reclaim it at short notice. This setup has no interruption handling and no autoscaler.
- **`--instance-types g4dn.xlarge`**: one NVIDIA T4 GPU.
- **`--ami-type AL2_x86_64_GPU`**: an Amazon Linux 2 AMI with the NVIDIA drivers installed.
- **`--labels node-type=gpu`**: the device plugin values files select this label.
- **`--taints key=nvidia.com/gpu,value=present,effect=NO_SCHEDULE`**: only pods that tolerate the taint are scheduled on this node.

### 2. Install the NVIDIA device plugin

Kubernetes does not see a GPU until a device plugin advertises it. This setup uses the [NVIDIA device plugin](https://github.com/NVIDIA/k8s-device-plugin), installed with Helm. The plugin has two sharing modes, time-slicing and MPS. They are mutually exclusive, so install one or the other.

#### Option 1: CUDA time-slicing

##### Step 1: Install the device plugin with the time-slicing values

```sh
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm repo update

helm upgrade -i nvidia-device-plugin nvdp/nvidia-device-plugin \
  --namespace nvidia-device-plugin \
  --create-namespace \
  --version 0.17.0 \
  --set gfd.enabled=true \
  --values cuda/cuda-time-slicing-values.yaml
```

##### Step 2: What the values file sets

`cuda/cuda-time-slicing-values.yaml` contains this sharing config:

```yaml
config:
  map:
    default: |-
      {
        "version": "v1",
        "sharing": {
          "timeSlicing": {
            "resources": [
              {
                "name": "nvidia.com/gpu",
                "replicas": 4
              }
            ]
          }
        }
      }
  default: "default"
```

- **`"timeSlicing"`**: pods that share the GPU take turns on it.
- **`"replicas": 4`**: the node advertises 4 `nvidia.com/gpu` instead of 1, so up to four pods can share the T4.
- There is no memory or compute limit per pod. The device plugin README says that with time-slicing nothing is done to isolate the workloads, and each one has access to the GPU memory.

#### Option 2: CUDA MPS (Multi-Process Service)

With MPS, a control daemon manages access to the GPU and gives each client a fixed share of memory and compute. The device plugin README (v0.17.0) describes its MPS support as experimental.

Steps 1 to 3 are what was done by hand on the node for the recording. The device plugin chart also deploys its own MPS control daemon (the `nvidia-device-plugin-mps-control-daemon` DaemonSet), so these manual steps may not be needed. That has not been tested.

##### Step 1: Connect to the GPU node

Open a shell on the GPU node with AWS Systems Manager (SSM):

```sh
aws ssm start-session --target $(aws ec2 describe-instances --region eu-west-1 \
  --filters "Name=instance-type,Values=g4dn.xlarge" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text) --region eu-west-1
```

##### Step 2: Check the GPU compute mode

```sh
nvidia-smi -q | grep "Compute Mode"
```

If it returns `Default`, switch to `Exclusive Process` mode. In this mode only one process, the MPS server, holds the GPU, and the other processes reach the GPU through it.

```sh
sudo nvidia-smi -c EXCLUSIVE_PROCESS
```

##### Step 3: Start the MPS control daemon

```sh
sudo nvidia-cuda-mps-control -d
```

##### Step 4: Install the device plugin with the MPS values

```sh
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm repo update

helm upgrade -i nvidia-device-plugin nvdp/nvidia-device-plugin \
  --namespace nvidia-device-plugin \
  --create-namespace \
  --version 0.17.0 \
  --set gfd.enabled=true \
  --values cuda/cuda-mps-values.yaml
```

##### Step 5: What the values file sets

`cuda/cuda-mps-values.yaml` contains this sharing config:

```yaml
config:
  map:
    default: |-
      {
        "version": "v1",
        "sharing": {
          "mps": {
            "resources": [
              {
                "name": "nvidia.com/gpu",
                "replicas": 4
              }
            ]
          }
        }
      }
  default: "default"
```

- **`"mps"`**: share the GPU with CUDA MPS.
- **`"replicas": 4`**: the node advertises 4 `nvidia.com/gpu`, and each one is limited to an equal share of the GPU's memory and compute. On a T4 with 15360 MiB that is 3840 MiB per pod. This matters for the results. See [what the recordings show](#time-slicing-and-mps-what-the-recordings-show).

### 3. Deploy the two Ollama releases

> **Warning:** Ollama has no authentication. Do not expose these services outside the cluster.

```sh
helm repo add ollama-helm https://helm.otwld.com/
helm repo update

helm upgrade -i ollama-1 ollama-helm/ollama --namespace ollama --create-namespace --values ollama/ollama-1-values.yaml
helm upgrade -i ollama-2 ollama-helm/ollama --namespace ollama --create-namespace --values ollama/ollama-2-values.yaml
```

`ollama/ollama-1-values.yaml` (the second file is the same apart from the model, `mistral`):

```yaml
ollama:
  gpu:
    enabled: true
    type: 'nvidia'
    number: 1

  # -- List of models to pull at container startup
  models:
    pull:
      - llama2

extraEnv:
  - name: NVIDIA_VISIBLE_DEVICES
    value: "all"
  - name: OLLAMA_DEBUG
    value: "1"

# Ollama has no authentication. Keep the service inside the cluster and
# reach it with kubectl port-forward (see README).
service:
  type: ClusterIP
```

- **`ollama.gpu.enabled: true`** and **`number: 1`**: the chart adds a limit of `nvidia.com/gpu: 1` to the container and a toleration for the `nvidia.com/gpu` taint.
- With sharing configured, one `nvidia.com/gpu` is one shared replica, not a whole GPU. That is how both pods land on the same T4.
- **`service.type: ClusterIP`**: the service is reachable only inside the cluster.
- No `runtimeClassName` is set, so the pods use the node's default container runtime. Earlier versions of these files set `runtimeClassName` under `ollama:`, where the chart does not read it, so it had no effect. The device plugin README says a RuntimeClass is only needed when the NVIDIA runtime is not the node's default.

![k9s pod list for the GPU node, all pods Running: aws-node, kube-proxy, the NVIDIA device plugin, GPU feature discovery, the node feature discovery worker, ollama-1 and ollama-2. The AWS account ID in the header is masked.](resources/images/gpu_node.png)

*The pods on the GPU node, shown in k9s. The grey block masks the AWS account ID.*

### Talk to the models

The services are `ClusterIP`, so forward one local port to each. Run these in two terminals and leave them running:

```sh
kubectl -n ollama port-forward svc/ollama-1 11434:11434
kubectl -n ollama port-forward svc/ollama-2 11435:11434
```

Then install the Python packages and start the chat between the two models:

```sh
pip install -r requirements.txt
python3 ollama_chat.py
```

`ollama_chat.py` reads the two base URLs from the environment. The defaults match the port-forwards above:

| Variable | Default | Service |
| --- | --- | --- |
| `OLLAMA_1_URL` | `http://localhost:11434` | `ollama-1` (llama2) |
| `OLLAMA_2_URL` | `http://localhost:11435` | `ollama-2` (mistral) |

To watch the GPU while they talk, run `./gpu-monitor.sh` in another terminal. The [zellij layout](resources/zellij/layout.md) puts the chat and the monitor side by side, as in the recordings.

## Time-slicing and MPS: what the recordings show

Both recordings show the chat on the left and `nvidia-smi`, refreshed every second, on the right. The figures below were read frame by frame from the two GIFs.

<table>
  <tr>
    <th align="left">Time-slicing, 25 Feb 2025</th>
    <th align="left">MPS, 26 Feb 2025</th>
  </tr>
  <tr>
    <td valign="top"><img src="resources/images/gpu-time-slicing.gif" alt="Terminal recording of the time-slicing run. Left pane: llama2 and mistral reply to each other. Right pane: nvidia-smi for a Tesla T4, memory rising to 13947 MiB and utilisation at 93 to 94% while a model answers." /></td>
    <td valign="top"><img src="resources/images/gpu-mps.gif" alt="Terminal recording of the MPS run. Left pane: llama2 and mistral reply to each other. Right pane: nvidia-smi for a Tesla T4 in exclusive process mode, memory rising to 6481 MiB and utilisation between 18% and 39%." /></td>
  </tr>
  <tr>
    <td valign="top">
      <b>Memory in use:</b> 8365 MiB after the first model loaded, 13947 to 13957 MiB of 15360 MiB with both loaded.<br>
      <b>Ollama processes:</b> 8362 MiB and 5582 MiB.<br>
      <b>GPU utilisation:</b> 93 to 94% while a model was answering, 0% between answers.<br>
      <b>Compute mode:</b> Default.<br>
      <b>Response speed:</b> not measured.
    </td>
    <td valign="top">
      <b>Memory in use:</b> 3235 MiB after the first model loaded, 6481 MiB of 15360 MiB with both loaded.<br>
      <b>Ollama processes:</b> 3206 MiB and 3246 MiB, plus 26 MiB for <code>nvidia-cuda-mps-server</code>.<br>
      <b>GPU utilisation:</b> 18 to 39% once both models were loaded.<br>
      <b>Compute mode:</b> E. Process (exclusive process).<br>
      <b>Response speed:</b> not measured.
    </td>
  </tr>
</table>

### Why the MPS figures are low (an inference, not tested)

Both values files in `cuda/` set `replicas: 4`. The setting means different things in the two modes. The quotes below are from the [NVIDIA device plugin README, v0.17.0](https://github.com/NVIDIA/k8s-device-plugin/blob/v0.17.0/README.md#shared-access-to-gpus).

- **Time-slicing.** `replicas` only sets how many pods can share the GPU. The README says "nothing special is done to isolate workloads that are granted replicas from the same underlying GPU, and each workload has access to the GPU memory". The two models took what they asked for: 8362 MiB and 5582 MiB.
- **MPS.** The README says the memory allowed per client is "limited to an equal fraction of the total device memory", and that the MPS control daemon "also limits the amount of compute capacity that can be consumed by a client". With `replicas: 4` on a 15360 MiB T4, that is 3840 MiB per pod.

Under MPS the two Ollama processes used 3206 MiB and 3246 MiB. Both are below 3840 MiB, and both are well below what the same models used under time-slicing. The most likely reading is that each model was held to a quarter of the GPU. If so, the MPS run compares a 25% cap with no cap. It does not show how the two modes compare when both models get the memory they need.

This is an inference from the configuration and the upstream documentation. It was not tested. There is no MPS run with a different `replicas` value, and no record of how much of each model Ollama placed on the GPU.

## Not done

- **A fair MPS run.** MPS with `replicas: 2`, so that each pod gets half of the GPU (7680 MiB). That is still less than the 8362 MiB the larger process used under time-slicing.
- **Timing.** Tokens per second for both modes. Ollama reports `eval_count` and `eval_duration` in the last chunk of a streamed response. `ollama_chat.py` does not record them.
- **GPU and CPU split.** Whether part of each model ran on the CPU under MPS. `ollama ps` shows the split. It was not captured.
- **Repeat runs and logs.** Each mode was run once. The evidence is two screen recordings and two screenshots.
- **Cost.** No price or bill was recorded, for Spot or On-Demand.
- **Spot interruption handling and autoscaling.** The GPU node group is fixed at one node.
- **MIG (Multi-Instance GPU).** Hardware partitioning of one GPU into isolated instances. NVIDIA supports MIG from the Ampere generation onwards ([supported GPUs](https://docs.nvidia.com/datacenter/tesla/mig-user-guide/supported-gpus.html)). The T4 is older, so MIG needs a different instance type. Not built.
- **Knative scale to zero.** Scaling the Ollama pods to zero when they are idle. Not built.

## Teardown

See [cleanup.md](cleanup.md).
