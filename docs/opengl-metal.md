# DS4 OpenGL compute on Apple silicon

This fork adds an opt-in connection between a Linux ARM64 container and a Metal
process running on the Mac. It supports the two compute shaders in the
[pinned DS4 bridge](https://github.com/GiorgioOppo/ds4/tree/839e660a3afe59d64b965dfead35dceed17b719c/ds4-metal-bridge).

| Work | Execution |
| --- | --- |
| DS4 Q8_0 projections, up to 16 tokens per dispatch | Apple GPU via Metal |
| DS4 BF16 projections, up to 64 tokens per dispatch | Apple GPU via Metal |
| EGL context, GLSL program objects and storage buffers | Mesa in Linux |
| Qwen4 attention, recurrent state and routed Q4_K experts | CPU in Linux |

This is a compute adapter for DS4. It does not expose a GPU device, a display,
general-purpose OpenGL acceleration, CUDA or Vulkan to Linux. An application
using another shader needs its own implementation and numerical tests.
Full-model throughput depends on VM transfers and the CPU work that remains
between GPU calls.

## Build and verify

Use Apple silicon, macOS 26 or later, [Xcode](../BUILDING.md), Git, Python 3 and
the [signed Apple Container package](https://github.com/apple/container/releases).
The fork was tested with Apple Container services 1.7.1. The installer provides
the services. Build the client from this fork to get the extra run option.

```bash
git clone https://github.com/GiorgioOppo/container-opengl.git
cd container-opengl
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --product container --disable-automatic-resolution
swift test --filter ContainerCommandsTests --disable-automatic-resolution
./scripts/opengl-metal host-test
container system start
./scripts/opengl-metal setup
./scripts/opengl-metal check
```

- `host-test` tests the Metal kernels and socket protocol without starting a VM.
- `setup` builds the Linux library, tests and DS4 binaries in a temporary Debian
  ARM64 container. It also builds the local `container-opengl-ds4:839e660` image
  with EGL and Mesa. Initial setup needs network access. Only the Dockerfile
  enters the runtime build context. Rerun setup after clearing the build
  directory or changing the container service's image store.
- `check` runs the projection tests twice with guest networking disabled. It
  checks numerical results and requires host confirmation for both kernels,
  positive GPU time, cache reuse during the first run and no reuse during the
  second. No model is needed.
- `./scripts/opengl-metal bench` measures projections, including a BF16 loop
  and a batch with the same inputs. `./scripts/opengl-metal mesa` explicitly
  uses the software renderer for comparison.

By default the launcher uses `.build/debug/container`. Set `CONTAINER_BIN` to
the path of another build of this fork to override it. The launcher checks
that the selected binary advertises `--opengl-metal`.

### Confirm GPU execution

Mesa can report `llvmpipe` while the supported projections execute on the GPU.
Look for the host's `Metal completed` messages. For example, a check on an
M1 Max produced these summaries, one per connection.

```text
ds4-host: Metal completed Q8_0=958 BF16=173 cache_hits=909 cache_bytes=5971576 gpu_us=80036
ds4-host: Metal completed Q8_0=958 BF16=173 cache_hits=0 cache_bytes=0 gpu_us=81617
```

The host counts successful command buffers and sums the difference between
Metal's GPU end and start timestamps. The microseconds exclude CPU work,
copies and socket latency. They vary per run. BF16 uses compensated FP32
accumulation and can differ slightly from a CPU FP64 reference.

## Use local Qwen4 weights

Supply your own compatible text GGUF. Use an absolute path and run one full
model at a time. The `tile` test reads metadata and 1 MiB of BF16 weights.
It compares 512 outputs against a double-precision reference and checks a
Metal cache hit. The full model stays out of that container.

```bash
model=/absolute/path/to/Qwen4-35B-A3B-Q4_K-Routed-BF16.gguf
./scripts/opengl-metal tile "$model"
./scripts/opengl-metal server "$model"
```

The server first runs a synthetic GPU check. It then mounts the model
read-only and publishes the API on `127.0.0.1:18080`. macOS may ask to allow
`container-runtime-linux` to read removable volumes if the GGUF is on external
storage. Wait for the server to report that it is listening. In another
terminal, from the repository root, run the three example requests.

```bash
python3 .build/opengl-metal/ds4/ds4-metal-bridge/tests/chat.py
```

Check for a new `Metal completed BF16` message **after** the server starts.
The initial preflight only confirms the synthetic workloads. Stop the
foreground server with Control-C. Use `./scripts/opengl-metal parity "$model"`
separately to compare single-token and batched prefill.

On a 64 GiB Mac with the matching 65,350,746,112-byte Qwen4 file, the pinned
launcher selects a 32 GiB VM, warm weights and a 65,536 MiB cache **ceiling**
per side. Cache entries are allocated on demand. Linux and Metal have separate
copies of eligible weights, and the large n-gram data remains file-backed.
The limit does not guarantee that the full model fits in memory. Review the
[pinned launcher's memory settings](https://github.com/GiorgioOppo/ds4/blob/839e660a3afe59d64b965dfead35dceed17b719c/ds4-metal-bridge/run)
before loading a large model. `DS4_METAL_CACHE_MIB` can override the server
budget, and `DS4_QWEN4_PREFILL_CHUNK=1` selects single-token prefill.

## Session and trust boundary

The launcher fetches the [MIT-licensed DS4 source](https://github.com/GiorgioOppo/ds4/blob/839e660a3afe59d64b965dfead35dceed17b719c/LICENSE)
at a fixed commit under `.build/opengl-metal/ds4`. It applies a
[small patch](../scripts/opengl-metal.patch) to a generated copy of the
launcher to use the fork's native flag. The original source stays intact.
Each GPU invocation starts a local Metal helper, stages the checked Linux
binaries, and cleans up the temporary session when the launcher exits.

For a caller managing its own running helper, the equivalent CLI invocation
for one projection test is shown below. The session path must refer to an
existing private directory owned by the caller, with a `gpu.sock` Unix socket
(mode 0600) and a `driver/` directory containing `libds4metal.so` and the test
binary. Use the wrapper for normal operation.

```bash
.build/debug/container run --rm --opengl-metal "$session" --network none \
  --memory 2G container-opengl-ds4:839e660 /ds4driver/test_opengl
```

The CLI checks the session, the resolved Linux ARM64 platform and conflicting
environment variables or mounts. Foreground execution with `--rm` ties the
container to the launcher's temporary resources. The runtime forwards the
socket to `/run/ds4-metal.sock` via vsock and mounts the staged driver directory
read-only at `/ds4driver`. The CLI sets `LD_PRELOAD` and `DS4_METAL_SOCKET` for
the guest. Ordinary runs without the option do not attach the bridge.

Use only trusted images and code. Any process with access to the guest socket
can submit numerical requests to the macOS helper and consume host resources.
The guest checks the exact GLSL source for compatibility before forwarding a
dispatch. The socket has no application-level authentication. Tensor data crosses the
VM boundary. The helper validates shapes, sizes and cache references, and
uses predefined Metal kernels. It never needs the model's filesystem path.
