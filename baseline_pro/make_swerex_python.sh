#!/bin/bash
# Build the portable Python that SWE-agent mounts into each SWE-bench Pro
# instance container. Run once per machine; the result is ~200MB and is NOT
# meant to be committed -- this script is.
#
# WHY THIS EXISTS
# ---------------
# SWE-ReX brings its runtime up by running `swerex-remote` INSIDE the instance
# container, so that container needs a Python >= 3.10. The sweap images cannot
# supply one, in four different ways:
#
#   * pipx (SWE-ReX's own fallback) cannot create a venv -- python3.x-venv is
#     absent, so ensurepip is missing (NodeBB);
#   * installing swe-rex directly needs Python >= 3.10 and many images ship 3.9
#     (gravitational/teleport is Debian 11 + Python 3.9.2);
#   * SWE-agent's `python_standalone_dir` default builds a standalone Python on
#     bookworm (glibc 2.36), which then will not run on glibc 2.31 images, and
#     its apt step fails outright on Alpine;
#   * some images point pip at a private proxy that no longer answers
#     (qutebrowser: index-url=http://127.0.0.1:9876/).
#
# Measured on four representative images, SWE-agent's stock default started 1 of
# 4. So the interpreter is supplied from outside instead: python-build-standalone
# links against glibc 2.17 and therefore runs in every glibc sweap image
# regardless of vintage. Alpine/musl images cannot run it, but they ship Python
# 3.10+, so configs/pro_sweagent_gpt54.yaml falls back to installing swe-rex with
# the container's own python there.
#
# The install path is baked into the console script's shebang, so this must be
# mounted at the SAME absolute path inside the container -- which is why the path
# appears literally in the config's docker_args and exec_shell.
set -euo pipefail
cd "$(dirname "$0")"

DEST="${DEST:-$(pwd -P)/cache/swerex-python}"
# python-build-standalone release. Pinned rather than "latest" so a rebuild months
# from now reproduces the same interpreter.
CPY_TAG="${CPY_TAG:-20250918}"
CPY_VER="${CPY_VER:-3.11.13}"
URL="https://github.com/astral-sh/python-build-standalone/releases/download/${CPY_TAG}/cpython-${CPY_VER}+${CPY_TAG}-x86_64-unknown-linux-gnu-install_only.tar.gz"
# Match the SWE-ReX the agent side runs (see Dockerfile.sweagent-pro), so the
# local and remote halves of the protocol are the same build.
SWEREX_SPEC="${SWEREX_SPEC:-swe-rex @ git+https://github.com/SWE-agent/SWE-ReX.git@5c995c365dfb1fd5bc56fda688be5d8538f9931f}"

if [ -x "$DEST/bin/swerex-remote" ]; then
    echo "already built: $DEST ($("$DEST/bin/swerex-remote" --version))"
    exit 0
fi

echo "downloading $URL"
mkdir -p "$DEST"
tmp=$(mktemp -d)
curl -fsSL -o "$tmp/cpython.tar.gz" "$URL"
tar xzf "$tmp/cpython.tar.gz" -C "$DEST" --strip-components=1
rm -rf "$tmp"

echo "installing swe-rex into it"
"$DEST/bin/python3" -m pip install --quiet "$SWEREX_SPEC"

"$DEST/bin/swerex-remote" --version >/dev/null
echo "built $DEST"
echo
echo "NOTE: this path is referenced literally in configs/pro_sweagent_gpt54.yaml"
echo "      (docker_args -v ... and exec_shell). If you build it elsewhere, update"
echo "      both places to match -- the shebang inside swerex-remote is absolute."
