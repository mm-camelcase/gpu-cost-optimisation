<h1 align="center">GPU cost optimisation on Kubernetes</h1>

<p align="center">
  <strong>Two Ollama models share one NVIDIA T4.</strong><br>
  llama2 and mistral run on one EKS Spot node. The NVIDIA device plugin shares the GPU in two ways, CUDA time-slicing and CUDA MPS, and this repo records one run of each.
</p>

<p align="center">
  <img alt="Kubernetes" src="https://img.shields.io/badge/Kubernetes-326CE5?logo=kubernetes&logoColor=white">
  <img alt="NVIDIA" src="https://img.shields.io/badge/NVIDIA-76B900?logo=nvidia&logoColor=white">
  <img alt="Ollama" src="https://img.shields.io/badge/Ollama-555555?logo=ollama&logoColor=white">
</p>

<p align="center">
  <a href="#run-it">Run it</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#results">Results</a> ·
  <a href="#limits">Limits</a> ·
  <a href="AGENTS.md">For agents</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/readme/overview-dark.svg">
    <img src="docs/readme/overview-light.svg" width="560" alt="Diagram: A laptop runs ollama_chat.py through two kubectl port-forward sessions. They reach two pods on one GPU Spot node in EKS, a g4dn.xlarge: ollama-1 with the model llama2 and ollama-2 with the model mistral. Each pod has a limit of one nvidia.com/gpu. The NVIDIA device plugin, set to replicas: 4, gives each pod one shared replica of the same GPU, in one of two modes. With time-slicing the pods take turns and there is no limit per pod. With MPS each pod gets an equal share of memory and compute. One mode runs at a time, on one NVIDIA Tesla T4 with 15360 MiB.">
  </picture>
</p>

**Status:** write-up of two recorded runs from February 2025, one of each mode, on different days. The setup has not been re-run since. Nothing was timed, and the MPS run is not a like-for-like comparison. See [Limits](#limits).

**Stack:** Kubernetes on Amazon EKS, NVIDIA device plugin 0.17.0, Helm, Ollama, Python 3.

One recorded run of each mode, with both models loaded:

| | Time-slicing, `replicas: 4` | MPS, `replicas: 4` |
| --- | --- | --- |
| GPU memory used | 13947 MiB of 15360 MiB | 6481 MiB of 15360 MiB |
| The two Ollama processes | 8362 MiB and 5582 MiB | 3206 MiB and 3246 MiB |
| GPU utilisation while a model was answering | 93 to 94% | 18 to 39% |
| Recorded | 25 Feb 2025 | 26 Feb 2025 |
| Source recording | [gpu-time-slicing.gif](resources/images/gpu-time-slicing.gif) and [zellij.png](resources/images/zellij.png) | [gpu-mps.gif](resources/images/gpu-mps.gif) |

The MPS figures are low most likely because `replicas: 4` under MPS caps each pod at a quarter of the GPU. See [Results](#results).

## What it shows

- **One GPU advertised as four.** Both device plugin values files set `replicas: 4`, so two pods that each ask for one `nvidia.com/gpu` land on the same T4. See [`cuda-time-slicing-values.yaml`](cuda/cuda-time-slicing-values.yaml) and [`cuda-mps-values.yaml`](cuda/cuda-mps-values.yaml).
- **Two models on that GPU at once.** [`ollama-1-values.yaml`](ollama/ollama-1-values.yaml) and [`ollama-2-values.yaml`](ollama/ollama-2-values.yaml) run llama2 and mistral. [`ollama_chat.py`](ollama_chat.py) makes the two models reply to each other, so both use the GPU.
- **Figures read from recordings, with their limits stated.** The measured figures come from [`gpu-time-slicing.gif`](resources/images/gpu-time-slicing.gif), [`gpu-mps.gif`](resources/images/gpu-mps.gif) and [`zellij.png`](resources/images/zellij.png). [Limits](#limits) says what they do not show.

## Run it

> [!WARNING]
> These commands create paid AWS resources: an EKS cluster and a GPU node. Ollama has no authentication. Do not expose these services outside the cluster.

These are the commands used for the recordings in February 2025. They have not been re-run since. Amazon EKS stopped publishing Amazon Linux 2 AMIs on 26 November 2025, and Kubernetes 1.32 was the last version with AL2 AMIs ([AWS FAQ](https://docs.aws.amazon.com/eks/latest/userguide/eks-ami-deprecation-faqs.html)). A new run needs a current Kubernetes version and a current GPU AMI type in steps 2 to 4 of part 1 below. That change has not been tested here.

You need the AWS CLI, `kubectl`, `helm` and Python 3.10 or later. `gpu-monitor.sh` also needs the Session Manager plugin for the AWS CLI. The commands assume two IAM roles already exist in the account: `EKSClusterRole` for the cluster and `EKSNodeRole` for the nodes. This repo does not create them.

<details>
<summary><strong>1. Create the EKS cluster and the two node groups</strong></summary>

**Step 1: Set the environment variables.** Replace the placeholders with your own values:

```sh
export AWS_ACCOUNT_ID="<aws-account-id>"
export SUBNET_IDS="<subnet-id-1>,<subnet-id-2>"
export SECURITY_GROUP_IDS="<security-group-id>"
export AWS_REGION="eu-west-1"
```

- **SUBNET_IDS**: the subnets for the EKS cluster. They must be in a VPC with internet connectivity or the private network access that EKS needs.
- **SECURITY_GROUP_IDS**: the security groups that control traffic to the cluster. They must allow Kubernetes communication and node access.

**Step 2: Create the EKS cluster.**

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

**Step 3: Create a CPU node group for system pods.**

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

**Step 4: Create the GPU Spot node group.**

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

</details>

<details>
<summary><strong>2. Install the NVIDIA device plugin, with time-slicing or with MPS</strong></summary>

Kubernetes does not see a GPU until a device plugin advertises it. This setup uses the [NVIDIA device plugin](https://github.com/NVIDIA/k8s-device-plugin), installed with Helm. The plugin has two sharing modes, time-slicing and MPS. They are mutually exclusive, so install one or the other.

```sh
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm repo update
```

**Option 1: CUDA time-slicing.** Install the device plugin with the time-slicing values:

```sh
helm upgrade -i nvidia-device-plugin nvdp/nvidia-device-plugin \
  --namespace nvidia-device-plugin \
  --create-namespace \
  --version 0.17.0 \
  --set gfd.enabled=true \
  --values cuda/cuda-time-slicing-values.yaml
```

**Option 2: CUDA MPS (Multi-Process Service).** Steps 1 to 3 are what was done by hand on the node for the recording. The device plugin chart also deploys its own MPS control daemon (the `nvidia-device-plugin-mps-control-daemon` DaemonSet), so these manual steps may not be needed. That has not been tested.

Step 1: open a shell on the GPU node with AWS Systems Manager (SSM).

```sh
aws ssm start-session --target $(aws ec2 describe-instances --region eu-west-1 \
  --filters "Name=instance-type,Values=g4dn.xlarge" "Name=instance-state-name,Values=running" \
  --query "Reservations[0].Instances[0].InstanceId" --output text) --region eu-west-1
```

Step 2: check the GPU compute mode.

```sh
nvidia-smi -q | grep "Compute Mode"
```

If it returns `Default`, switch to `Exclusive Process` mode. In this mode only one process, the MPS server, holds the GPU, and the other processes reach the GPU through it.

```sh
sudo nvidia-smi -c EXCLUSIVE_PROCESS
```

Step 3: start the MPS control daemon.

```sh
sudo nvidia-cuda-mps-control -d
```

Step 4: install the device plugin with the MPS values.

```sh
helm upgrade -i nvidia-device-plugin nvdp/nvidia-device-plugin \
  --namespace nvidia-device-plugin \
  --create-namespace \
  --version 0.17.0 \
  --set gfd.enabled=true \
  --values cuda/cuda-mps-values.yaml
```

</details>

<details>
<summary><strong>3. Deploy the two Ollama releases</strong></summary>

Ollama has no authentication. Do not expose these services outside the cluster.

```sh
helm repo add ollama-helm https://helm.otwld.com/
helm repo update

helm upgrade -i ollama-1 ollama-helm/ollama --namespace ollama --create-namespace --values ollama/ollama-1-values.yaml
helm upgrade -i ollama-2 ollama-helm/ollama --namespace ollama --create-namespace --values ollama/ollama-2-values.yaml
```

</details>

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

To watch the GPU while they talk, run `./gpu-monitor.sh` in another terminal. It opens an SSM session on the GPU node and runs `watch -n 1 nvidia-smi`. The [zellij layout](resources/zellij/layout.md) puts the chat and the monitor side by side, as in the recordings.

To delete everything afterwards, follow [cleanup.md](cleanup.md).

## How it works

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

![k9s pod list for the GPU node, all pods Running: aws-node, kube-proxy, the NVIDIA device plugin, GPU feature discovery, the node feature discovery worker, ollama-1 and ollama-2. The AWS account ID in the header is masked.](resources/images/gpu_node.png)

*The pods on the GPU node, shown in k9s. The grey block masks the AWS account ID.*

### The two sharing modes

The two values files in `cuda/` hold the same sharing config, apart from the name of the mode. `cuda/cuda-time-slicing-values.yaml` contains this:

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

`cuda/cuda-mps-values.yaml` has `"mps"` in place of `"timeSlicing"`.

- **`"replicas": 4`**: the node advertises 4 `nvidia.com/gpu` instead of 1, so up to four pods can share the T4.
- **`"timeSlicing"`**: pods that share the GPU take turns on it. There is no memory or compute limit per pod. The device plugin README says that with time-slicing nothing is done to isolate the workloads, and each one has access to the GPU memory.
- **`"mps"`**: a control daemon manages access to the GPU and gives each client a fixed share of memory and compute. Each of the 4 `nvidia.com/gpu` is limited to an equal share of the GPU's memory and compute. On a T4 with 15360 MiB that is 3840 MiB per pod. This matters for the results. See [why the MPS figures are low](#why-the-mps-figures-are-low-an-inference-not-tested).
- The device plugin README (v0.17.0) describes its MPS support as experimental.

<details>
<summary><strong>The Ollama values file, and what each setting does</strong></summary>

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

</details>

## Results

Both recordings show the chat on the left and `nvidia-smi`, refreshed every second, on the right. The figures below were read frame by frame from the two GIFs.

![Two nvidia-smi outputs side by side for a Tesla T4. Left, time-slicing: 13947 MiB of 15360 MiB in use, 94% utilisation, two ollama processes at 8362 MiB and 5582 MiB. Right, MPS: 6481 MiB of 15360 MiB in use, 30% utilisation, an nvidia-cuda-mps-server process and two ollama processes at 3206 MiB and 3246 MiB.](resources/images/time-slicing-vs-mps-nvidia-smi.png)

*nvidia-smi on a Tesla T4 (g4dn.xlarge Spot node on EKS) with llama2 and mistral loaded. Left: time-slicing, 25 Feb 2025. Right: one frame of the MPS recording, 26 Feb 2025. The outlines mark the figures in the table at the top of this page.*

| | Time-slicing, 25 Feb 2025 | MPS, 26 Feb 2025 |
| --- | --- | --- |
| Memory in use, first model loaded | 8365 MiB | 3235 MiB |
| Memory in use, both loaded | 13947 to 13957 MiB of 15360 MiB | 6481 MiB of 15360 MiB |
| Ollama processes | 8362 MiB and 5582 MiB | 3206 MiB and 3246 MiB, plus 26 MiB for `nvidia-cuda-mps-server` |
| GPU utilisation | 93 to 94% while a model was answering, 0% between answers | 18 to 39% once both models were loaded |
| Compute mode | Default | E. Process (exclusive process) |
| Response speed | Not measured | Not measured |

The time-slicing recording, 25 Feb 2025:

<img src="resources/images/gpu-time-slicing.gif" alt="Terminal recording of the time-slicing run. Left pane: llama2 and mistral reply to each other. Right pane: nvidia-smi for a Tesla T4, memory rising to 13947 MiB and utilisation at 93 to 94% while a model answers." />

The MPS recording, 26 Feb 2025:

<img src="resources/images/gpu-mps.gif" alt="Terminal recording of the MPS run. Left pane: llama2 and mistral reply to each other. Right pane: nvidia-smi for a Tesla T4 in exclusive process mode, memory rising to 6481 MiB and utilisation between 18% and 39%." />

### Why the MPS figures are low (an inference, not tested)

Both values files in `cuda/` set `replicas: 4`. The setting means different things in the two modes. The quotes below are from the [NVIDIA device plugin README, v0.17.0](https://github.com/NVIDIA/k8s-device-plugin/blob/v0.17.0/README.md#shared-access-to-gpus).

- **Time-slicing.** `replicas` only sets how many pods can share the GPU. The README says "nothing special is done to isolate workloads that are granted replicas from the same underlying GPU, and each workload has access to the GPU memory". The two models took what they asked for: 8362 MiB and 5582 MiB.
- **MPS.** The README says the memory allowed per client is "limited to an equal fraction of the total device memory", and that the MPS control daemon "also limits the amount of compute capacity that can be consumed by a client". With `replicas: 4` on a 15360 MiB T4, that is 3840 MiB per pod.

Under MPS the two Ollama processes used 3206 MiB and 3246 MiB. Both are below 3840 MiB, and both are well below what the same models used under time-slicing. The most likely reading is that each model was held to a quarter of the GPU. If so, the MPS run compares a 25% cap with no cap. It does not show how the two modes compare when both models get the memory they need.

This is an inference from the configuration and the upstream documentation. It was not tested. There is no MPS run with a different `replicas` value, and no record of how much of each model Ollama placed on the GPU.

## Limits

What the numbers are, and what they are not:

- They come from one run of each mode, on different days. They were read frame by frame from the recordings in `resources/images/`. There are no logs.
- Nothing was timed. This repo makes no claim about which mode answers faster.
- The MPS run is not a like-for-like comparison. See [why the MPS figures are low](#why-the-mps-figures-are-low-an-inference-not-tested).

What the setup is not:

- The commands have not been re-run since February 2025. They use Amazon Linux 2 AMIs, which Amazon EKS no longer publishes. A run with a current Kubernetes version and AMI type has not been tested here.
- The manual MPS steps on the node may not be needed. That has not been tested. The device plugin README (v0.17.0) describes its MPS support as experimental.
- The commands take existing subnets, security groups and two IAM roles as inputs. This repo does not create them.
- Ollama has no authentication. The services stay `ClusterIP`.
- There are no tests. The check reads the two scripts for syntax errors and calls nothing.

Not done:

- **A fair MPS run.** MPS with `replicas: 2`, so that each pod gets half of the GPU (7680 MiB). That is still less than the 8362 MiB the larger process used under time-slicing.
- **Timing.** Tokens per second for both modes. Ollama reports `eval_count` and `eval_duration` in the last chunk of a streamed response. `ollama_chat.py` does not record them.
- **GPU and CPU split.** Whether part of each model ran on the CPU under MPS. `ollama ps` shows the split. It was not captured.
- **Repeat runs and logs.** Each mode was run once. The evidence is two screen recordings and two screenshots.
- **Cost.** No price or bill was recorded, for Spot or On-Demand.
- **Spot interruption handling and autoscaling.** The GPU node group is fixed at one node.
- **MIG (Multi-Instance GPU).** Hardware partitioning of one GPU into isolated instances. NVIDIA supports MIG from the Ampere generation onwards ([supported GPUs](https://docs.nvidia.com/datacenter/tesla/mig-user-guide/supported-gpus.html)). The T4 is older, so MIG needs a different instance type. Not built.
- **Knative scale to zero.** Scaling the Ollama pods to zero when they are idle. Not built.

## Work on it

```sh
bash -n gpu-monitor.sh && python3 -c "import ast; ast.parse(open('ollama_chat.py').read())"
```

The check reads both scripts for syntax errors and calls nothing. There are no tests.

Coding agents: read [`AGENTS.md`](AGENTS.md) first. It has the check command and the rules on paid AWS commands and on adding figures.

## Related

- [NVIDIA device plugin for Kubernetes](https://github.com/NVIDIA/k8s-device-plugin), and its [notes on shared access to GPUs, v0.17.0](https://github.com/NVIDIA/k8s-device-plugin/blob/v0.17.0/README.md#shared-access-to-gpus).
- [Amazon EKS: Amazon Linux 2 AMI deprecation FAQ](https://docs.aws.amazon.com/eks/latest/userguide/eks-ami-deprecation-faqs.html).
- [cleanup.md](cleanup.md): teardown steps.
- [layout.md](resources/zellij/layout.md): the terminal layout used for the recordings.

## Licence

[MIT](LICENSE)
