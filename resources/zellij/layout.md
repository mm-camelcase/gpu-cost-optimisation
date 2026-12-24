# Zellij

Zellij allows you to open multiple windows and tabs within a terminal. A zellij configuration can be saved to a file called a zellij layout.

## Zellij Layouts

The layout used in this demo : [ai_gpu_dashboard.kdl](ai_gpu_dashboard.kdl)

![Zellij layout with two panes: the chat between the two models on the left and nvidia-smi on the right](../images/zellij.png)

To use this layout, first start the two `kubectl port-forward` sessions described in the [README](../../README.md#talk-to-the-models). Then save `ai_gpu_dashboard.kdl` to `~/.config/zellij/layouts/` and from `gpu-cost-optimisation` project home run  

```bash
zellij delete-session --force AI-GPU-Demo && \
zellij --session AI-GPU-Demo --layout ai_gpu_dashboard
```