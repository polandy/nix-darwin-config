# ComfyUI (image generation, host `amst`)

[ComfyUI](https://github.com/Comfy-Org/ComfyUI) generates images on the Mac Studio. Other programs use its API on port 8188; from an allowed client the same address also shows its web interface. It starts at boot, without a login. Design and memory: [docs/dev/ai-server.md](../dev/ai-server.md#comfyui).

It has no password. Only the hosts in `/etc/ollama/allowed-clients`, the list Ollama uses, reach the port; everyone else is refused ([how the allowlist works](./ammi.md#access)). An allowed client can run any workflow and see all images.

## First start

The first switch creates the account `_comfyui` (uid and gid 553, which must be free). Over SSH it needs System Settings → General → Sharing → Remote Login → ⓘ → **Allow full disk access for remote users**; otherwise it stops with a message.

After `just switch`, in a terminal on the Mac:

```bash
comfyui-models   # about 29 GB; asks for your password, because it runs as ComfyUI's account
comfyui-check
```

ComfyUI already runs before the models are there and finds them without a restart. If the download breaks off, run `comfyui-models` again: it goes on where it stopped. A file gets its final name only once its hash is right.

`comfyui-check` tests the allowlist, the API, that the GPU is used, and the hash of every model. Reading all models takes a while.

From an allowed client, `curl -s http://<amst-ip>:8188/system_stats` must answer; from any other host the port must refuse the connection.

## Which model for what

| Task | Model | `UNETLoader` | `CLIPLoader`, type | `VAELoader` |
|------|-------|--------------|--------------------|-------------|
| A new picture from a text | Z-Image-Turbo | `z_image_turbo_bf16.safetensors` | `qwen_3_4b.safetensors`, `lumina2` | `ae.safetensors` |
| The same character in new scenes, or a change to a picture | FLUX.2 klein 4B | `flux-2-klein-4b.safetensors` | `qwen_3_4b.safetensors`, `flux2` | `flux2-vae.safetensors` |

klein takes up to four reference pictures ([Black Forest Labs](https://docs.bfl.ml/flux_2/flux2_overview.md)). Scale each to about one megapixel (`ImageScaleToTotalPixels`), then pass it through `VAEEncode` and a `ReferenceLatent` node, chained one after the other. Describe the new scene in the prompt. It is distilled: 4 steps with `Flux2Scheduler`, CFG 1, and `EmptyFlux2LatentImage` as the empty picture. ComfyUI's blueprint "Image Edit (Flux.2 Klein 4B)" is made for the base model: put in the file from the table, 4 steps and CFG 1.

## Where things are

Everything is in `/var/lib/comfyui`. Administrators can read it, only ComfyUI's account `_comfyui` can write.

| Path | Content |
|------|---------|
| `output/` | Everything ComfyUI saves: images, and also videos or models written by a save node. **Files are deleted after 30 days**, checked daily; `outputMaxAgeDays` changes that, `null` keeps them |
| `input/` | Uploaded images. Never cleaned up |
| `models/` | Models, one folder per kind |
| `user/` | Settings and saved workflows |
| `comfyui.log` | Log, rotated at 10 MB, five old ones kept |

An image contains the workflow and the prompt that made it. Remove the metadata before you pass one on, if that matters.

## Add a model

Add an entry to `my.comfyui.models` in `hosts/amst/default.nix`:

```nix
{
  url = "https://huggingface.co/<owner>/<repo>/resolve/<commit>/<path>/<file>.safetensors";
  sha256 = "<sha256>";
  folder = "loras";
}
```

- **url:** with the commit, not `main`. Hugging Face shows the commit under "Files and versions" → "History".
- **sha256:** on the file's page on Hugging Face.
- **folder:** the folder below `models/`, such as `diffusion_models`, `text_encoders`, `vae`, `loras` or `checkpoints`.

Then `just switch` and `comfyui-models`. Check first that the model fits into the [memory plan](../dev/ai-server.md#memory-plan-256-gb).

`comfyui-models` deletes no finished file, so a model removed from the list stays on disk until you delete it: `sudo rm /var/lib/comfyui/models/<folder>/<file>`. If it reports that a file exists with another hash, move that file away and run it again.

Custom nodes, ComfyUI-Manager and the paid partner nodes are switched off.

## Operation

| Task | How |
|------|-----|
| Status | `comfyui-check` |
| Restart | `sudo launchctl kickstart -k system/org.nixos.comfyui` |
| Give the memory back | `curl -X POST http://127.0.0.1:8188/free -H 'Content-Type: application/json' -d '{"unload_models": true, "free_memory": true}'` |
| Port does not answer | `sudo tail /var/lib/comfyui/comfyui.log`, `cat /var/log/comfyui-pf.log` |

ComfyUI keeps the models in memory after an image, up to about 24 GB with Z-Image-Turbo, until the call above or a restart. The next image loads them again: about 30 seconds instead of 7 at 1024x1024.
