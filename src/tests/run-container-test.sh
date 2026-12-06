#!/usr/bin/env bash

# run-container-test.sh
# Builds Containerfile and runs the built container to echo and verify all
# installed tooling versions. Supports both Podman and Docker so local tests
# mirror the GitHub Actions Container Installation Test workflow.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

ENGINE="${CONTAINER_ENGINE:-auto}"
PROFILE="${INSTALL_CONFIG:-full-install.yaml}"
SECTIONS="${INSTALL_SECTIONS:-}"
IMAGE_TAG="${CONTAINER_IMAGE_TAG:-ubuntu-devbox-installer:local}"
NO_CACHE=false
BUILD_ONLY=false

show_help() {
    cat << 'EOF'
Usage: src/tests/run-container-test.sh [OPTIONS]

Build Containerfile and run the container to verify and echo all tooling versions.

Options:
  -e, --engine <auto|podman|docker>  Container runtime to use (default: auto; prefers podman if installed)
  -p, --profile <file>               Config profile to install (default: full-install.yaml)
  -s, --sections <list>              Optional comma-separated sections override
  -t, --tag <image:tag>              Image tag (default: ubuntu-devbox-installer:local)
      --no-cache                     Build without layer cache
      --build-only                   Build the image without running version verification
  -h, --help                         Show this help message

Examples:
  bash src/tests/run-container-test.sh --engine podman --profile minimal-install.yaml
  bash src/tests/run-container-test.sh --engine podman --profile full-install.yaml
  CONTAINER_ENGINE=docker bash src/tests/run-container-test.sh
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -e|--engine)
            ENGINE="$2"
            shift 2
            ;;
        -p|--profile)
            PROFILE="$2"
            shift 2
            ;;
        -s|--sections)
            SECTIONS="$2"
            shift 2
            ;;
        -t|--tag)
            IMAGE_TAG="$2"
            shift 2
            ;;
        --no-cache)
            NO_CACHE=true
            shift
            ;;
        --build-only)
            BUILD_ONLY=true
            shift
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            show_help >&2
            exit 1
            ;;
    esac
done

# Resolve container runtime
if [ "$ENGINE" = "auto" ]; then
    if command -v podman >/dev/null 2>&1; then
        ENGINE="podman"
    elif command -v docker >/dev/null 2>&1; then
        ENGINE="docker"
    else
        echo "❌ Neither podman nor docker is installed." >&2
        exit 1
    fi
elif [ "$ENGINE" != "podman" ] && [ "$ENGINE" != "docker" ]; then
    echo "❌ Unsupported container engine: $ENGINE (expected auto, podman, or docker)" >&2
    exit 1
fi

if ! command -v "$ENGINE" >/dev/null 2>&1; then
    echo "❌ Requested container engine '$ENGINE' is not installed." >&2
    exit 1
fi

echo "=================================================================="
echo "DevBox Container Installation Test"
echo "Engine:   $ENGINE ($("$ENGINE" --version | head -n 1))"
echo "Profile:  $PROFILE"
if [ -n "$SECTIONS" ]; then
    echo "Sections: $SECTIONS"
fi
echo "Image:    $IMAGE_TAG"
echo "=================================================================="
echo ""

engine_prefix=("$ENGINE")
run_extra_args=()
build_extra_args=()

if [ "$ENGINE" = "podman" ]; then
    build_extra_args+=(--format docker)
    # In headless / non-systemd user sessions, Podman's default systemd cgroup
    # manager fails with an sd-bus permission error unless cgroupfs is used.
    if ! systemctl --user show-environment >/dev/null 2>&1; then
        engine_prefix+=(--cgroup-manager=cgroupfs)
        build_extra_args+=(--isolation chroot)
        run_extra_args+=(--cgroups=disabled)
    fi
fi

build_args=(
    build
    -f "$REPO_ROOT/Containerfile"
    --build-arg "INSTALL_CONFIG=$PROFILE"
    -t "$IMAGE_TAG"
)

if [ -n "$SECTIONS" ]; then
    build_args+=(--build-arg "INSTALL_SECTIONS=$SECTIONS")
fi

if [ "$NO_CACHE" = "true" ]; then
    build_args+=(--no-cache)
fi

build_args+=("${build_extra_args[@]}" "$REPO_ROOT")

echo "🔨 Building container image..."
"${engine_prefix[@]}" "${build_args[@]}"

if [ "$BUILD_ONLY" = "true" ]; then
    echo "✅ Build completed (--build-only set)."
    exit 0
fi

echo ""
echo "🚀 Running container to echo and verify installed tooling versions..."
"${engine_prefix[@]}" run --rm \
    "${run_extra_args[@]}" \
    -e SKIP_DOCKER_AUTOSTART=1 \
    "$IMAGE_TAG" \
    /opt/ubuntu-devbox-installer/src/tests/verify-container-versions.sh "$PROFILE"
