# comfyui-runpod

A baseline for running a ComfyUI-based tool on a persistent RunPod Pod (and on
your own GPU with the same image). Copy it to start a new project; read
[DESIGN.md](DESIGN.md) for the reasoning and the lessons behind it.

What you get:

- **A pinned image** (`Dockerfile`, `build.sh`): ComfyUI core, torch from the CUDA
  index (cu130, or cu128 for older drivers), custom nodes pinned by commit, our
  own nodes, workflows. The build fails if a node pack doesn't import.
- **A boot script** (`start.sh`) that waits for the volume, keeps ComfyUI's
  folders on it, fetches missing models from `models.txt` (Hugging Face, an R2
  bucket or another volume) with SHA-256 checks, and puts a password (nginx basic
  auth) in front of ComfyUI, because RunPod's proxy URLs are public.
- **Tools** (`tools/`, Python standard library only):
  - `pod.py`: create / update / recreate / stop / start / delete the pod, volumes; tries
    datacenter x GPU lists in order; never drops the password on an update.
  - `gpus.py`: GPU stock by datacenter, ranked by price per GB of VRAM; `--cheapest` for the
    cheapest in-stock GPUs anywhere (secure, community and spot prices).
  - `comfy.py`: run an API-format workflow on the pod or locally, upload inputs,
    download results without overwriting; `check` lists node types a workflow
    uses that the running ComfyUI doesn't have.
  - `hf-sha256.py`: fill `models.txt`'s SHA-256 column from Hugging Face.
  - `template-models.py`: `models.txt` and `custom_nodes.txt` lines from official ComfyUI
    templates (or any workflow file), with sizes, SHA-256s and pinned node commits.
  - `new-project.sh`: a new project folder from the baseline, optionally from an example.
  - `fill-volume.py`: fill a volume from inside its datacenter with a throwaway pod (from the
    `models.txt` URLs or R2), check the SHA-256s, delete the pod.
  - `populate-volume.sh`: seed a volume from your machine through the S3 gateway (small files).
  - `fetch-models.sh`: copy models from a Cloudflare R2 bucket (also used at boot).
  - `share-models.py`: several projects on one machine share one local models folder
    (each `models/` becomes a symlink to it), so a model is downloaded once. Local only;
    see [Several projects on one machine](#several-projects-on-one-machine-one-models-folder).
- **Local runs** (`run-local.sh`): the image on your GPU, folders mounted; ports and folders in `~/.config/run-local/<project>.conf`, 127.0.0.1 unless you set `BIND` (and `AUTH_FILE` for a password). The same script works in every project made from this one.

**Using an AI coding agent?** Point it at [AGENTS.md](AGENTS.md). It covers
what to ask you up front, which steps need your confirmation (anything
billable), the order of work, and a first message you can give it.

## Layout

```
project.conf        names, image, datacenters, GPUs, ports: edit this first
project.local.conf  your machine's overrides (gitignored)
models.txt          every model: <subdir> <url> [sha256]
custom_nodes.txt    third-party nodes: <git url> <commit>
custom_nodes/       our own nodes (example: Output Name From Image)
workflows/          UI workflows, seeded into ComfyUI's Workflows sidebar
api/                API-format workflows for tools/comfy.py (smoke.json needs no model)
examples/           ready model lists, pinned nodes and workflows per model family
app/                optional second web app next to ComfyUI (see app/README.md)
Dockerfile build.sh start.sh run-local.sh
tools/              pod.py gpus.py comfy.py hf-sha256.py template-models.py new-project.sh share-models.py
                    fill-volume.py rp.py
                    volume-job.sh populate-volume.sh fetch-models.sh
```

## Starting a new project

From an example ([examples/](examples/README.md): FLUX.1, Qwen-Image, Krea 2,
Marigold, LTX-2.3, Wan 2.2, Wan 2.2 Animate, MiniMax H3), which brings its
models, pinned nodes, workflows and settings:

```bash
tools/new-project.sh --list
tools/new-project.sh qwen-image ../my-qwen && cd ../my-qwen && git init
```

Or from scratch:

```bash
tools/new-project.sh --empty ../my-tool && cd ../my-tool && git init
$EDITOR project.conf                       # PROJECT, IMAGE, POD_NAME, VOLUME_NAME, AUTH_FILE, ...
(umask 077; mkdir -p ~/.api/runpod; echo 'me:a-long-password' > ~/.api/runpod/my-tool.auth)
$EDITOR models.txt && tools/hf-sha256.py --write
```

Then add workflows (`workflows/`, and API exports in `api/`) and, only if needed,
custom nodes (`custom_nodes.txt`). DESIGN.md section 12 is the full checklist.

## Build and test locally

```bash
./build.sh --cu128 --cache            # quick local build: IMAGE:<sha>-cu128 + latest-cu128
./run-local.sh                        # or --cpu without a GPU
tools/comfy.py status
tools/comfy.py run api/smoke.json --set 1.image=@some.png --out results/
tools/comfy.py check workflows/*.json   # every node type installed?
./run-local.sh stop
```

Release builds: commit, then `./build.sh --push` and `./build.sh --cu128 --push`
(no cache, clean tree required, tagged by commit).

### Several projects on one machine: one models folder

Each project downloads its models into its own `models/`. With several projects
side by side, `tools/share-models.py` moves them into one shared folder, in the
`models.txt` layout (`diffusion_models/`, `vae/`, ...), and makes each project's
`models/` a symlink to it, so a model is downloaded once and every project finds it.
`run-local.sh`, `start.sh` and your scripts keep using `./models` as before.

```bash
cd ..                                              # the folder that holds the projects
comfyui-runpod/tools/share-models.py check  proj-a proj-b   # paths two projects want with different SHA-256s
comfyui-runpod/tools/share-models.py adopt  proj-a proj-b   # move into ./models, link each project's models/
comfyui-runpod/tools/share-models.py status proj-a proj-b   # where each models/ points
```

- The shared folder is `models/` beside the first project (`--store DIR` for another,
  on the same filesystem: files are moved, not copied).
- `adopt` stops if `check` finds a clash. A file that's already in the shared folder is
  dropped from the project only if it's the same file or has the same SHA-256;
  anything else stays, is reported, and that project keeps its own `models/`.
- A new project from `tools/new-project.sh` starts with its own `models/`: run `adopt`
  on it (before or after its first download) to link it too.
- **Git:** `/models` in this repo's `.gitignore` covers the symlink. Older projects with
  `models/` (folders only) show `models` as untracked: change it to `/models`, or add
  `/models` to `.git/info/exclude`.
- **Never upload a shared `models/`** (`tools/r2.sh push`, a volume sync): it holds every
  project's files. Upload single files, or the paths in that project's `models.txt`.
- Local only: pods still get their models from `models.txt`, R2 or a network volume.
- Each project's ComfyUI lists every project's models in its loaders.

**Adding a model by hand.** Put it in the shared folder and every linked project's
running container has it at once (they all mount that folder):

- Use the subfolder the loader reads: `loras/`, `vae/`, `diffusion_models/`,
  `text_encoders/`, `upscale_models/`, ... (not the top level).
- Then refresh ComfyUI: **R** in the browser tab, or reload the page. It doesn't watch
  the folder; no restart is needed.
- Copy or download it under another name and rename it when it's complete; a
  half-written file shows up in the list and fails to load.
- This baseline's images see every subfolder (ComfyUI's `models/` is linked to the
  mount). An image that maps only some subfolders in its own `extra_model_paths.yaml`
  sees only those; others need a line there and a rebuild.
- Node packs with fixed paths (e.g. `microsoft/<repo>/...`, rembg, BiRefNet) only find
  a file at the exact path they expect.
- Pods don't get it: add a `models.txt` line (`tools/hf-sha256.py --write` fills in
  the SHA-256) if a workflow you'll run on RunPod needs it.

**Links instead of copies.** A container sees only what's inside the mounted folder:

| In the shared folder | In the container |
|---|---|
| hardlink (`ln FILE ...`) to a file anywhere on the same filesystem | works |
| relative symlink to a file inside the shared folder (`ln -s ../vae/x.safetensors`) | works |
| symlink to a file outside the shared folder (e.g. `~/Downloads/x.safetensors`) | **broken**: ComfyUI still lists it, then fails to load it |

So link a file that lives elsewhere with a hardlink (same filesystem only), or move
it into the shared folder. Deleting either name of a hardlinked file keeps the other.

## Run on RunPod

API key: `RUNPOD_API_KEY`, or the file in `RUNPOD_KEY_FILE` (default
`~/.api/runpod/api.key`). S3 key (for the gateway): the file in
`S3_CREDENTIALS_FILE` (default `~/.api/runpod/s3-credentials`, with
`aws_access_key_id = ...` and `aws_secret_access_key = ...`). Set `DATACENTERS`
in `project.conf` first.

```bash
tools/gpus.py --vram 24                         # who has stock, where
tools/pod.py create-volume US-KS-2              # VOLUME_NAME-ks, VOLUME_GB
tools/fill-volume.py US-KS-2                    # models.txt -> that volume, by a throwaway pod
tools/pod.py create --image IMAGE:<sha>-cu128   # tries DATACENTERS x GPU_TYPES
tools/pod.py status                             # URLs; open ComfyUI, log in with AUTH_FILE's user:password
tools/comfy.py run api/smoke.json --pod --set 1.image=@some.png
tools/pod.py update --image IMAGE:<new sha>-cu128
tools/pod.py stop                               # or: delete --yes (network volumes stay)
```

Filling the volume first (above) makes the pod's first boot quick. Otherwise
models arrive on first boot, from `MODELS_SOURCE` in `project.conf`:

- `url` (default): each `models.txt` URL.
- `r2`: the project's prefix in your R2 bucket (`R2_PREFIX`), then URLs for
  anything not there. `pod.py` puts the read-only key and the prefix into the
  pod env. In one test R2 was 1.6x faster than Hugging Face (DESIGN.md section 4).

### Models in Cloudflare R2

One bucket for all projects, one prefix per project (`R2_PREFIX`, e.g.
`qwen-image/models`), laid out like `models/`:

```bash
tools/r2.sh push ./models      # upload (read-write key); prints models.txt lines for new files
                               # (not in a project whose models/ is shared: share-models.py)
tools/r2.sh list               # what's under the prefix
tools/fill-volume.py US-KS-2 --source r2   # R2 -> a volume, by a pod in its datacenter
```

Files that exist only in R2 (your LoRAs, Civitai downloads) go into `models.txt`
as `<subdir> r2:<name> <sha256>`: they're fetched only from R2 and checked like
every other file. Public models can stay on Hugging Face URLs, or be pushed to
R2 too, for speed.

Other options, via `--env` on `create`/`update`:

- `MODELS_SOURCE=s3:<DC>:<volume id>` plus `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`:
  copy from another seeded volume. That key opens every volume; update the pod
  without it afterwards.
- `HF_TOKEN` for gated Hugging Face repos; `COMFY_ARGS="--cache-lru 10"` and
  other ComfyUI flags.

No network volume where the GPUs are: `tools/pod.py create --pod-volume-gb 50`
(the pod's own disk; deleted with the pod).

## Status

Tested 2026-10-24 on the local machine:

- `./build.sh --cu128` builds the image, including the node-import check.
- `run-local.sh --cpu` boots it. `start.sh` downloads the example model and
  checks its SHA-256, renames a file with the wrong checksum to `.bad`, and
  carries on when a download fails. Files end up owned by the host user.
- `tools/comfy.py` runs `api/smoke.json` (upload, queue, wait, download).
- With `POD_AUTH` set: 401 without the password or with a wrong one, 200 with
  it, websockets pass, and the password is not visible in the process list.
- The read-only API calls (`gpus.py`, `pod.py status` and `volumes`) work.
- `examples/`: every workflow's node types exist in the baseline's ComfyUI; the
  wan2.2-animate image builds with its three node packs (examples/README.md).
- On RunPod, `fill-volume.py` filled a test volume from the `models.txt` URLs
  and from R2 (CPU pods), checked the SHA-256s, reported a wrong checksum as a
  failure (exit 1), and deleted the pod each time.
- R2 (2026-10-24): `tools/r2.sh push`/`list` with a per-project prefix; a CPU boot
  with `MODELS_SOURCE=r2` fetched an `r2:` entry from the prefix (checksum OK)
  and the rest from its URL; without R2 the `r2:` entry is reported, not
  downloaded; `pod.py` builds the R2 env. Fill-speed test, R2 vs Hugging Face:
  DESIGN.md section 4.

Not tested yet in this baseline:

- `pod.py create`, `update` and the other billable calls. Their code is carried
  over from earlier projects, where it ran.
- The cu130 build.
- `MODELS_SOURCE=s3:` at boot.
- `fill-volume.py --push`.
- `populate-volume.sh` with the SHA-256 column.

Serverless isn't included; DESIGN.md section 10 has the notes for it.

## License and thanks

MIT (see [LICENSE](LICENSE)). Copy it, change it, build on it. ComfyUI, the
models and any custom nodes you add come under their own licenses.

If this saved you time and you're new to RunPod, signing up through my
[referral link](https://runpod.io?ref=jon5epyp) is a way to say thanks.
