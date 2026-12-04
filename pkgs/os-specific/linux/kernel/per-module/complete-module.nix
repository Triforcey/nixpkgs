# Per-module kernel packager: module-level "complete build" tier.
#
# Produces a drop-in external-module artifact for one in-tree module:
# the full .ko (linked, kmodigest-signed via kernelModuleMakeFlags'
# cmd_sign override, compressed by modinst) plus its .ko.cer, ready for
# pkgs.aggregateModules (which merges per-module certs into modules.cer).
#
# The tier RESUMES the compile-only drv's stage-1 artifacts instead of
# recompiling: the module's sources and stage-1 outputs are placed at the
# exact sandbox paths the compile drv used, so the recorded command lines
# match and Kbuild finds every object up to date. Only modpost (for this
# module), the modfinal link and modinst (sign/compress/install) run here.
#
# Where the symbol data comes from (honesty note): modpost consumes
#   1. the core's Module.symvers (vmlinux + built-in exports), and
#   2. KBUILD_EXTRA_SYMBOLS entries generated here by running the core's
#      modpost over the dependency modules' composite .o files (from the
#      compile drv's accumulated outputs). With CONFIG_MODVERSIONS unset
#      these entries carry names/namespaces but no real CRCs - enough for
#      symbol resolution and warning hygiene. Modules whose dependency edges
#      the mapper missed (documented limitation) still build: modpost only
#      warns, the undefined symbols are resolved at insmod time, and the
#      authoritative Module.symvers is generated once in the final drv.
{
  lib,
  stdenv,
  kmod,
  xz,
  kernel,
  core,
  compileDrv,
  info,
  kernelModuleMakeFlags,
}:

let
  inherit (kernel) modDirVersion version;

  # The kernelPackages' kernelModuleMakeFlags carry KBUILD_OUTPUT=<kernel.dev>;
  # we build against the core drv's build tree instead, so drop it.
  makeFlags' = builtins.filter (f: !(lib.hasPrefix "KBUILD_OUTPUT=" f)) kernelModuleMakeFlags;
  quotedFlags = lib.concatMapStringsSep " " lib.escapeShellArg makeFlags';
in

stdenv.mkDerivation {
  pname = "linux-module-${info.name}";
  inherit version;

  dontUnpack = true;

  # Output is signed, xz-compressed modules (updates/*.ko.xz + *.cer):
  # no linked ELF for the generic fixup phase to touch (patchelf would
  # only emit "wrong ELF type" noise), and modpost/sign/xz ran in
  # buildPhase.
  dontFixup = true;

  outputs = [ "out" ];

  nativeBuildInputs = kernel.moduleBuildDependencies ++ [ kmod xz ];

  env = {
    coreDev = "${core.dev}";
    coreSource = "${core.source}";
    compileDrv = "${compileDrv}";
  };

  buildPhase = ''
    runHook preBuild

    coreBuild="$coreDev/lib/modules/${modDirVersion}/build"

    # Writable copy of the core build tree: the store path is read-only,
    # and the single-ko flow writes modules.order into make's cwd (which
    # -C points at the build tree). Reflink keeps the copy cheap; the
    # generated shim is repointed at the copy so kbuild does not re-exec
    # into the read-only original.
    buildTree="$PWD/kbuild"
    cp -a --reflink=auto "$coreBuild/." "$buildTree/"
    chmod -R u+w "$buildTree"
    sed -i "s|^export KBUILD_OUTPUT.*|export KBUILD_OUTPUT = $buildTree|" "$buildTree/Makefile"

    # Recreate the compile drv's exact sandbox layout so the recorded
    # command lines match and nothing is recompiled.
    mkdir -p "modsrc/$(dirname "${info.dir}")"
    cp -a --reflink=auto "$compileDrv/self/." "modsrc/${info.dir}/"
    # store paths are read-only; make writable so later copies can
    # overwrite and modpost/modfinal can write into the tree
    chmod -R u+w modsrc

    # extra source dirs the mapper detected (relative-include targets);
    # needed if make decides to recompile anything
    while IFS= read -r line; do
      case "$line" in
        extraDirs=*) extraDirs="''${line#extraDirs=}" ;;
        extraIncDirs=*) extraIncDirs="''${line#extraIncDirs=}" ;;
      esac
    done < "$compileDrv/manifest.txt"
    for d in $extraDirs; do
      if [ -d "$coreSource/$d" ]; then
        mkdir -p "modsrc/$d"
        cp -a --reflink=auto "$coreSource/$d/." "modsrc/$d/"
        chmod -R u+w "modsrc/$d"
      elif [ -d "$coreDev/lib/modules/${modDirVersion}/source/$d" ]; then
        # The retained dev source tree is the patched source with include/
        # and the kept headers - use it when the snapshot output predates a
        # source-layout change.
        mkdir -p "modsrc/$d"
        cp -a --reflink=auto "$coreDev/lib/modules/${modDirVersion}/source/$d/." "modsrc/$d/"
        chmod -R u+w "modsrc/$d"
      else
        echo "per-module: extraDir $d absent from core source and dev source; skipping" >&2
      fi
    done

    # Bare-name quoted includes resolved via the module Makefile's
    # -I$(srctree)/x flags: srctree is the pruned dev tree, so point gcc
    # at the modsrc copies of the mapper-detected dirs instead.
    # Explicit -I roots only: dirs the sandbox cannot resolve on its own
    # (mapper extraFlagDirs - srctree candidates, trace dirs). Everything
    # else in extraDirs resolves via the makefile's own -I\$(src)/x flags
    # (which evaluate to modsrc paths) or the in-tree copies; an extra -I
    # would diverge from the real build's search order (xe:
    # -Imodsrc/i915 shadowed the compat-i915-headers shim). Falls back to
    # the full extraDirs list when the compile drv recorded no split.
    extraIncFlags=""
    for d in ''${extraIncDirs:-$extraDirs}; do
      extraIncFlags="$extraIncFlags -I$PWD/modsrc/$d"
    done

    mkdir -p modsrc/a/b

    # KBUILD_EXTRA_SYMBOLS: run the core's modpost over the dependency
    # modules' composite .o files to dump their exported symbols.
    if [ -s "$compileDrv/dep-manifest.txt" ]; then
      objlist=()
      while IFS=$'\t' read -r depName depPath; do
        [ -n "$depName" ] || continue
        obj="$depPath/self/$depName.o"
        if [ -f "$obj" ]; then
          objlist+=("$obj")
        else
          echo "warning: dep $depName has no composite object at $obj" >&2
        fi
      done < "$compileDrv/dep-manifest.txt"
      if [ ''${#objlist[@]} -gt 0 ]; then
        # -M enables the symvers dump, -o names it (-M is a boolean flag in
        # Kbuild, not a filename option); -i feeds the core's vmlinux
        # symvers to cut unresolved-symbol noise
        "$buildTree/scripts/mod/modpost" -w -M -o extra.symvers \
          -i "$buildTree/Module.symvers" "''${objlist[@]}" \
          || echo "warning: dep symvers extraction failed; continuing without it" >&2
      fi
    fi

    extraArgs=()
    if [ -f extra.symvers ]; then
      extraArgs+=("KBUILD_EXTRA_SYMBOLS=$PWD/extra.symvers")
    fi

    # modules_install implies modules: modpost (this module only) + modfinal
    # link + modinst (kmodigest sign, compression, install, depmod maps).
    # Single-module FULL build via Kbuild's single-ko flow (make M=dir
    # <name>.ko): it writes a one-entry modules.order in the make cwd,
    # runs modpost (once, for exactly this module) and modfinal, then
    # removes the temporary file. KBUILD_MODPOST_WARN=1: a module whose
    # deps are not in the provided symvers gets warnings instead of
    # errors - the undefined symbols are resolved at insmod time against
    # the aggregated tree, which is the honest semantics for a drop-in
    # artifact.
    # O= pins the objtree at the writable copy: kbuild re-execs when
    # cwd != objtree, and the shim regenerated during modules_prepare
    # would otherwise point back at the read-only store path.
    make -C "$buildTree" -j"$NIX_BUILD_CORES" \
      ${quotedFlags} \
      "O=$buildTree" \
      "KCFLAGS=-I$PWD/modsrc/a/b ''${extraIncFlags}" \
      "KBUILD_MODPOST_WARN=1" \
      "M=$PWD/modsrc/${info.dir}" \
      "''${extraArgs[@]}" \
      "${info.name}.ko"

    # Install exactly this module: modinst (sign/compress/install) reads
    # MODORDER from the make cwd, so point it at a one-entry list.
    sed -i "s|^export KBUILD_OUTPUT.*|export KBUILD_OUTPUT = $buildTree|" "$buildTree/Makefile"
    echo "${info.name}.o" > "$buildTree/modules.order"
    echo "${info.name}.o" > "modsrc/${info.dir}/modules.order"
    make -C "$buildTree" -j"$NIX_BUILD_CORES" \
      ${quotedFlags} \
      "O=$buildTree" \
      "M=$PWD/modsrc/${info.dir}" \
      "INSTALL_MOD_PATH=$out" \
      modules_install
    rm -f "$buildTree/modules.order"

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    # External M= installs land under updates/ (shadows the in-tree
    # module of the same name - the intended drop-in semantics). The
    # build covers every =m module in the Kbuild dir; keep only the
    # requested module's files (.ko*, including its .ko.cer).
    find "$out/lib/modules/${modDirVersion}" -type f \
      ! -name '${info.name}.ko*' ! -name 'modules.*' -delete
    # depmod maps at the tree root collide with the kernel modules tree in
    # aggregateModules; the aggregator regenerates them itself.
    rm -f "$out/lib/modules/${modDirVersion}"/modules.*
    runHook postInstall
  '';

  passthru = {
    inherit (info) dir;
    inherit compileDrv core;
  };

  meta = {
    description = "drop-in complete build of the in-tree kernel module ${info.name} (kernel ${version})";
    platforms = [ kernel.stdenv.hostPlatform.system ];
  };
}
