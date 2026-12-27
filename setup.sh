#!/usr/bin/env bash

set -euo pipefail

declare -r tag="${INPUT_TAG}"

declare -r ROOT_DIR="$(dirname $(realpath "${BASH_SOURCE[0]}"))"
declare -r ARCHIVES_DIR="${ROOT_DIR}/.neovim-cache/archives"
declare -r REPOS_DIR="${ROOT_DIR}/.neovim-cache/repos"
declare -r INSTALLATION_DIR="${ROOT_DIR}/neovim"

declare -r TOOLS_DIR="${ROOT_DIR}/.neovim-cache/tools"

# candidate archive names, newest naming scheme first
declare -a prebuilt_package_names=()
# zig target name, used for source builds
declare zig_platform=""
case "${RUNNER_OS}-${RUNNER_ARCH}" in
  Linux-X64)
    prebuilt_package_names=("nvim-linux-x86_64.tar.gz" "nvim-linux64.tar.gz")
    zig_platform="x86_64-linux"
    ;;
  Linux-ARM64)
    prebuilt_package_names=("nvim-linux-arm64.tar.gz")
    zig_platform="aarch64-linux"
    ;;
  macOS-X64)
    prebuilt_package_names=("nvim-macos-x86_64.tar.gz" "nvim-macos.tar.gz")
    zig_platform="x86_64-macos"
    ;;
  macOS-ARM64)
    prebuilt_package_names=("nvim-macos-arm64.tar.gz" "nvim-macos.tar.gz")
    zig_platform="aarch64-macos"
    ;;
  *)
    echo "Unsupported platform: ${RUNNER_OS} ${RUNNER_ARCH}" >&2
    exit 1;
esac

declare -r prebuilt_package_base_url="https://github.com/neovim/neovim/releases/download/${tag}"

declare -r repo_url="https://github.com/neovim/neovim"

function command_exists() {
  type "${1}" >/dev/null 2>&1
}

function is_darwin() {
  [[ "${RUNNER_OS}" = "macOS" ]]
}

function is_linux() {
  [[ "${RUNNER_OS}" = "Linux" ]]
}

function setup_apt_packages() {
  local apt_bin="apt"
  if command_exists apt-fast; then
    apt_bin="apt-fast"
  fi
  echo "Installing packages: $*"
  sudo $apt_bin install -qq --yes "$@"
}

function setup_brew_packages() {
  echo "Installing packages: $*"
  printf 'brew "%s"\n' $* |  brew bundle --no-lock --file=-
}

function get_latest_reposiotry() {
  mkdir -p "${REPOS_DIR}"

  local -r repo_uri="${1}"
  local -r repo_dir="${2}"

  echo "Repository URI: ${repo_uri}"
  if [[ ! -d "${repo_dir}" ]]; then
    echo "Cloning repository..."
    git clone --recursive "${repo_uri}" "${repo_dir}"
    pushd "${repo_dir}" >/dev/null
  else
    echo "Pulling latest commits..."
    pushd "${repo_dir}" >/dev/null
    git fetch --all --tags
    git submodule update --init
  fi

  popd >/dev/null
}

# bundled libghostty-vt needs zig, expects cwd to be the neovim repository
function setup_zig_if_needed() {
  if ! grep -qs "GHOSTTY" cmake.deps/deps.txt; then
    return
  fi

  local -r zig_version="$(sed -n 's/.*\.minimum_zig_version *= *"\([^"]*\)".*/\1/p' build.zig.zon 2>/dev/null)"
  if [[ -z "${zig_version}" ]]; then
    echo "Failed to detect required zig version!" >&2
    exit 1
  fi

  if command_exists zig && [[ "$(zig version)" = "${zig_version}" ]]; then
    echo "Using zig ${zig_version}"
    return
  fi

  local -r zig_dir="${TOOLS_DIR}/zig-${zig_version}"
  if [[ ! -x "${zig_dir}/zig" ]]; then
    echo "Installing zig ${zig_version}..."

    local -r index_url="https://ziglang.org/download/index.json"
    local -r release="$(curl -fsSL "${index_url}" | jq -r --arg v "${zig_version}" --arg p "${zig_platform}" '.[$v][$p] | "\(.tarball) \(.shasum)"')"
    local -r tarball_url="${release% *}"
    local -r shasum="${release#* }"
    if [[ -z "${tarball_url}" || "${tarball_url}" = "null" ]]; then
      echo "zig ${zig_version} not available for ${zig_platform}!" >&2
      exit 1
    fi

    local -r archive="${TOOLS_DIR}/$(basename "${tarball_url}")"
    mkdir -p "${zig_dir}"
    curl -fsSL --output "${archive}" "${tarball_url}"
    echo "${shasum}  ${archive}" | shasum -a 256 -c -
    tar --strip-components=1 -xJf "${archive}" -C "${zig_dir}"
    rm -f "${archive}"
  fi

  export PATH="${zig_dir}:${PATH}"
  echo "Using zig $(zig version)"
}

function setup_from_source() {
  get_latest_reposiotry "${repo_url}" "${REPOS_DIR}/neovim"
  pushd "${REPOS_DIR}/neovim" >/dev/null

  local ref="stable"
  if git tag --list | grep -q "${tag}"; then
    ref="${tag}"
  elif test "${tag}" = "nightly"; then
    ref="master"
  elif test "${tag}" = "source"; then
    ref="master"
  fi
  git checkout "${ref}"

  echo "Installing dependencies..."

  if is_darwin; then
    setup_brew_packages ninja libtool automake cmake pkg-config gettext curl
  fi

  if is_linux; then
    setup_apt_packages ninja-build gettext libtool libtool-bin autoconf automake cmake g++ pkg-config unzip curl
  fi

  setup_zig_if_needed

  # bundled deps are extracted inside the neovim repository. ghostty reads
  # `git tag --points-at HEAD` for its version and panics on neovim's tags.
  # https://github.com/neovim/neovim/issues/43362
  export GIT_CEILING_DIRECTORIES="${REPOS_DIR}/neovim/.deps"

  echo "Running build..."
  make distclean
  make CMAKE_BUILD_TYPE=Release CMAKE_INSTALL_PREFIX="${INSTALLATION_DIR}" cmake

  echo "Installing..."
  make install

  echo "Setting PATH..."
  echo "${INSTALLATION_DIR}/bin" >> ${GITHUB_PATH}
}

function is_prebuilt_package_available() {
  local status_code="$(curl -sL --head --write-out "%{http_code}" --output /dev/null "${1}")"
  test "${status_code}" = "200"
}

# prints the first available prebuilt package name
function find_prebuilt_package_name() {
  local name
  for name in "${prebuilt_package_names[@]}"; do
    if is_prebuilt_package_available "${prebuilt_package_base_url}/${name}"; then
      echo "${name}"
      return
    fi
  done
}

function setup_prebuilt_package() {
  local -r prebuilt_package_filename="$(find_prebuilt_package_name)"
  if [[ -n "${prebuilt_package_filename}" ]]; then
    mkdir -p "${ARCHIVES_DIR}"

    echo "Downloading archive: ${prebuilt_package_filename}"
    curl --progress-bar --continue-at - --output "${ARCHIVES_DIR}/${prebuilt_package_filename}" -L "${prebuilt_package_base_url}/${prebuilt_package_filename}"

    echo "Extracting archive..."
    tar --strip-components=1 -xzf "${ARCHIVES_DIR}/${prebuilt_package_filename}" -C "${INSTALLATION_DIR}"

    echo "Setting PATH..."
    echo "${INSTALLATION_DIR}/bin" >> ${GITHUB_PATH}
  else
    echo "Prebuilt package for tag '${tag}' not available!"
    echo "Falling back to source compilation."
    echo
    setup_from_source
  fi
}

mkdir -p "${INSTALLATION_DIR}"

if test "${tag}" = "source"; then
  setup_from_source
else
  setup_prebuilt_package
fi
