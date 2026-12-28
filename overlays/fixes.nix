# Nixpkgs fixes overlay
# Workarounds for packages that are broken or need adjustments on aarch64-linux / CUDA 13
final: prev: {
  # V8's SimdMemCopy, compiled only on arm64 with NEON, uses CHAR_BIT without
  # including <climits>. GCC 15's libstdc++ pulled it in transitively; GCC 16's
  # does not, so nodejs_26 fails to build on aarch64 (x86_64 never compiles
  # that path). llama-cpp builds its web UI with nodejs_latest, so this takes
  # the llama-cpp playbook down with it. V8 main still has the bare CHAR_BIT,
  # so there is no upstream patch to fetch yet.
  nodejs-slim_26 = prev.nodejs-slim_26.overrideAttrs (oldAttrs: {
    postPatch = (oldAttrs.postPatch or "") + ''
      substituteInPlace deps/v8/src/base/memcopy.h \
        --replace-fail '#include <stdlib.h>' $'#include <stdlib.h>\n\n#include <climits>'
    '';
  });

  pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
    (python-final: python-prev: {
      # compressed-tensors imports psutil in its offload code, and upstream's
      # setup.py lists it in install_requires, but the nixpkgs derivation
      # doesn't propagate it.
      #
      compressed-tensors = python-prev.compressed-tensors.overridePythonAttrs (oldAttrs: {
        dependencies = (oldAttrs.dependencies or [ ]) ++ [ python-final.psutil ];
      });

      # MAGMA is in torch's closure purely to provide GPU LAPACK, and nixpkgs
      # adds it unconditionally under cudaSupport -- a ~3500-object CUDA build,
      # about half an hour on the Spark. On CUDA 13 cuSOLVER covers the paths
      # that matter: torch compiles its MAGMA torch.linalg.eig path only when
      # CUSOLVER_VERSION < 11702, its MAGMA triangular_solve path is ROCm-only,
      # and lu_factor's default backend falls through to cuSOLVER/cuBLAS when
      # MAGMA is absent.
      #
      # What this gives up: torch.backends.cuda.preferred_linalg_library("magma")
      # now raises rather than selecting a backend, and batched non-square
      # lu_factor loses the MAGMA path that torch's own comment calls the
      # fastest. Note 14 call sites guard on AT_MAGMA_ENABLED and only the four
      # above were read, so treat the rest of torch.linalg on GPU as untested
      # here.
      #
      # USE_MAGMA=0 on its own saves no build time, because nixpkgs would still
      # realise magma as a declared input, so drop it from buildInputs too.
      torch = python-prev.torch.overrideAttrs (oldAttrs: {
        env = (oldAttrs.env or { }) // {
          USE_MAGMA = "0";
        };
        buildInputs = prev.lib.filter
          (
            drv: drv == null || (drv.pname or drv.name or "") != "magma"
          )
          oldAttrs.buildInputs;
      });

      # torchaudio's suite runs ~2,200 CPU tests, taking anywhere from 3 to 59
      # minutes on the Spark depending on load, and is flaky:
      # test_decoder_inference_torchscript_consistency (Tacotron2) failed once
      # and passed on retry for the same derivation, its decoder stopping after
      # 1 frame instead of 300. vllm depends on torchaudio, so a flaky failure
      # here takes vllm and the system closure down with it.
      torchaudio = python-prev.torchaudio.overridePythonAttrs {
        doCheck = false;
      };

      # vllm now depends on flashinfer-jit-cache, which AOT-compiles
      # flashinfer's whole kernel set once per entry in cudaCapabilities
      # (roughly 3,200 nvcc jobs each). On the Spark, 12.0 is only in that
      # list for torch's sake (see flake.nix), and the 12.0 provider is
      # wasted: its shared modules are built for the 12.x family, which the
      # 12.1 provider also covers, and its SM120-only extras are pinned to
      # sm_120a, which cannot run on an sm_121 GPU. So when 12.1 is targeted,
      # skip the 12.0 provider. ulysses_lowp, a multi-GPU all-to-all module
      # that flashinfer gates on sm120, then JIT-compiles on first use.
      flashinfer-jit-cache = python-prev.flashinfer-jit-cache.override {
        cudaCapabilities =
          let
            caps = python-final.torch.cudaCapabilities;
          in
          if builtins.elem "12.1" caps then prev.lib.remove "12.0" caps else caps;
      };

      # vllm-flash-attn hard-codes FlashAttention-2's arch list as
      # "8.0+PTX", so on SM12x it ships only sm_80 cubins and compute_80
      # PTX, and every FA2 kernel is JIT-compiled by the driver. A driver can
      # only JIT PTX from a toolkit no newer than itself -- CUDA minor-version
      # compatibility does not cover PTX JIT -- so with CUDA 13.4 PTX (ISA
      # 9.4) on a CUDA 13.2 driver, vllm dies at engine init with
      # cudaErrorUnsupportedPtxVersion. Add 12.0 so the Spark gets sm_120
      # cubins, which run on its sm_121; other arch lists are unaffected.
      #
      # nixpkgs swaps vllm-flash-attn's csrc/cutlass submodule for vllm's own
      # cutlass, and backports Dao-AILab/flash-attention#1719 to port the
      # Hopper (FA3) epilogue to that cutlass's API. Since vllm 0.33 it is
      # cutlass v4.7.1, which also makes SM100_MMA_F8F6F4_SS a class template,
      # so flash-attn's hopper/utils.h no longer compiles. Build it as upstream
      # vllm does instead: against its own submodule (cutlass v3.9), with no
      # patches -- #1719 is wrong for v3.9's API. Drop this once nixpkgs
      # does the same, or flash-attn moves to cutlass 4.x.
      #
      # vllm's requirements also list six (for Python > 3.11), which it used
      # to get transitively through python-dateutil. nixpkgs' python-dateutil
      # no longer depends on six, so pythonRuntimeDepsCheck now fails with
      # "six not installed". Drop that part once nixpkgs adds six to vllm.
      vllm = (python-prev.vllm.override {
        vllm-flash-attn = python-prev.vllm.vllm-flash-attn.overrideAttrs (old: {
          patches = [ ];
          postPatch = (old.postPatch or "") + ''
            substituteInPlace CMakeLists.txt \
              --replace-fail \
                'cuda_archs_loose_intersection(FA2_ARCHS "8.0+PTX"' \
                'cuda_archs_loose_intersection(FA2_ARCHS "8.0+PTX;12.0"'
          '';
          buildPhase = old.buildPhase + ''
            rm csrc/cutlass
            ln -s ${final.fetchFromGitHub {
              name = "cutlass-source";
              owner = "NVIDIA";
              repo = "cutlass";
              # flash-attention's csrc/cutlass submodule pin (v3.9)
              rev = "62750a2b75c802660e4894434dc55e839f322277";
              hash = "sha256-eL64JYiFAqrn6OJDzijpMR4DbEB4El/8yT7++iCZBlE=";
            }} csrc/cutlass
          '';
        });
      }).overridePythonAttrs (old: {
        dependencies = old.dependencies ++ [ python-final.six ];
      });
    })
  ];
}
