#!/bin/bash

readonly BOARDS_PATTERN="$1"
readonly CLI_VERSION="$2"
readonly LIBRARIES="$3"
readonly ADDITIONAL_URL="$4"
readonly EXAMPLE_PATTERN="$5"
readonly CUSTOM_CONFIG="$6"

readonly CORE_PATH="$HOME/.arduino15/packages/STMicroelectronics/hardware/stm32"
readonly LIBRARIES_PATH="$HOME/Arduino/libraries"
readonly EXAMPLES_FILE="examples.txt"
readonly OUTPUT_FILE="compile-result.txt"
readonly DEFAULT_ADDITIONAL_URL="https://github.com/stm32duino/BoardManagerFiles/raw/main/package_stmicroelectronics_index.json"
readonly DEV_ADDITIONAL_URL="https://github.com/stm32duino/BoardManagerFiles/raw/dev/package_stmicroelectronics_index.json"
echo "compile-result=$OUTPUT_FILE" >>"$GITHUB_OUTPUT"

# Use python venv
python3 -m venv "$HOME/venv"
source "$HOME/venv/bin/activate"
python3 -m pip install --quiet --upgrade packaging

# Determine cli archive
readonly CLI_ARCHIVE="arduino-cli_${CLI_VERSION}_Linux_64bit.tar.gz"

options=(--ci -f "$EXAMPLES_FILE")

# Download the arduino-cli
wget --no-verbose --directory-prefix="$HOME" "https://downloads.arduino.cc/arduino-cli/$CLI_ARCHIVE" || {
  exit 1
}
# Extract the arduino-cli to $HOME/bin
mkdir "$HOME/bin"
tar --extract --file="$HOME/$CLI_ARCHIVE" --directory="$HOME/bin" || {
  exit 1
}

# Other way to install arduino-cli but only the latest one
# curl -fsSL https://raw.githubusercontent.com/arduino/arduino-cli/master/install.sh | sh

# Add arduino-cli to the PATH
export PATH=$PATH:$HOME/bin

# Remove leading/trailing spaces
trim() {
  sed --expression='s/^[[:space:]]*//' --expression='s/[[:space:]]*$//' <<<"$1"
}

# Print the value of a library.properties field
# $1: library path, $2: field name
library_property() {
  trim "$(sed --quiet "s/^$2=//p" "$1/library.properties" | head --lines=1)"
}

# Print the path of an installed library
# $1: library name, as defined in its library.properties
installed_library_path() {
  local properties
  for properties in "$LIBRARIES_PATH"/*/library.properties; do
    if [ -f "$properties" ] && [ "$(library_property "${properties%/*}" name)" = "$1" ]; then
      echo "${properties%/*}"
      return 0
    fi
  done
  return 1
}

# Scan PR description for the keywords:
# - /use-core-repo with optional PR number
#   Example: /use-core-repo or /use-core-repo #1234
# - /use-lib-repo with a library repository and optional PR number, one keyword per library
#   Example: /use-lib-repo STM32RTC or /use-lib-repo STM32RTC#123
CORE_PR_NUMBER=""
LIB_REPOS=()
USE_CORE_REPO="false"
EFFECTIVE_ADDITIONAL_URL="$ADDITIONAL_URL"
if [ -n "$GITHUB_TOKEN" ] && [ -n "$GITHUB_REPOSITORY" ] && [ -f "${GITHUB_EVENT_PATH:-}" ]; then
  PR_NUMBER=$(python3 -c "
import json, sys
try:
    d = json.load(open('$GITHUB_EVENT_PATH'))
    print(d.get('pull_request', d.get('issue', {})).get('number', ''))
except Exception:
    pass
" 2>/dev/null)
  if [ -n "$PR_NUMBER" ]; then
    echo "Scanning PR #$PR_NUMBER description for /use-core-repo and /use-lib-repo keywords..."
    PR_BODY=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$PR_NUMBER" --jq '.body // ""' 2>/dev/null)
    RESULT=$(python3 -c "
import sys, re
body = sys.stdin.read()
# Check if /use-core-repo keyword exists
if re.search(r'(?i)/use-core-repo', body):
    # Try to extract optional PR number
    matches = re.findall(r'(?i)/use-core-repo\s+#(\d+)', body)
    if matches:
        # Use the last occurrence
        print('PR:' + matches[-1])
    else:
        # No PR number specified, use main branch
        print('MAIN')
" <<<"$PR_BODY" 2>/dev/null || true)
    
    if [[ "$RESULT" == PR:* ]]; then
      CORE_PR_NUMBER="${RESULT#PR:}"
      USE_CORE_REPO="true"
      echo "Found /use-core-repo with PR reference: #$CORE_PR_NUMBER"
    elif [ "$RESULT" = "MAIN" ]; then
      USE_CORE_REPO="true"
      echo "Found /use-core-repo keyword - will use main branch"
    fi

    # One "<owner>/<repository> [PR number]" per line, the last occurrence of a repository wins
    mapfile -t LIB_REPOS < <(python3 -c "
import re, sys
repos = {}
for args in re.findall(r'(?i)/use-lib-repo\b([^\r\n]*)', sys.stdin.read()):
    m = re.match(r'[ \t]+(?:([\w-]+)/)?([\w.-]*[\w-])(?:[ \t]*#(\d+))?(?=[\s.,;]|$)', args)
    if m:
        owner, repo, pr = m.groups()
        repos[repo.lower()] = f'{owner or \"stm32duino\"}/{repo} {pr or \"\"}'
    else:
        print(f'Ignoring invalid keyword: /use-lib-repo{args}', file=sys.stderr)
print(*repos.values(), sep='\n', end='')
" <<<"$PR_BODY")
    for lib_repo in "${LIB_REPOS[@]}"; do
      read -r repo pr <<<"$lib_repo"
      echo "Found /use-lib-repo: $repo ${pr:+PR #$pr}"
    done
  fi
fi

if [ "$USE_CORE_REPO" = "true" ] && [ "$ADDITIONAL_URL" = "$DEFAULT_ADDITIONAL_URL" ]; then
  EFFECTIVE_ADDITIONAL_URL="$DEV_ADDITIONAL_URL"
  echo "Switching additional URL to dev index for /use-core-repo: $EFFECTIVE_ADDITIONAL_URL"
else
  echo "Using additional URL: $EFFECTIVE_ADDITIONAL_URL"
fi

# Update the code index and install the required CORE
arduino-cli config init --additional-urls "$EFFECTIVE_ADDITIONAL_URL"
arduino-cli core update-index
arduino-cli core install STMicroelectronics:stm32 || {
  exit 1
}
CORE_VERSION=$(eval ls "$CORE_PATH")
readonly CORE_VERSION_PATH="$CORE_PATH/$CORE_VERSION"

if [ "$USE_CORE_REPO" = "true" ]; then
  # Remove the existing core and replace it with the repository version
  # Important note: using latest version from the repository may introduce some new dependencies.
  # It is advised to set the additional URL to the dev branch of the board manager file to ensure
  # compatibility with the main branch of the core:
  # additional-url: 'https://github.com/stm32duino/BoardManagerFiles/raw/dev/package_stmicroelectronics_index.json'
  rm -rf "$CORE_VERSION_PATH"
  if [ -n "$CORE_PR_NUMBER" ]; then
    # Clone without --depth 1 to allow gh pr checkout to fetch the PR ref
    gh repo clone stm32duino/Arduino_Core_STM32 "$CORE_VERSION_PATH" -- --recurse-submodules || {
      exit 1
    }
    echo "Checking out core PR #$CORE_PR_NUMBER..."
    (cd "$CORE_VERSION_PATH" && gh pr checkout "$CORE_PR_NUMBER") || {
      exit 1
    }
    (cd "$CORE_VERSION_PATH" && git submodule update --init --recursive) || {
      exit 1
    }
  else
    # Clone the main branch
    gh repo clone stm32duino/Arduino_Core_STM32 "$CORE_VERSION_PATH" -- --recurse-submodules --depth 1 || {
      exit 1
    }
  fi
fi


# Install libraries if needed
if [ -z "$LIBRARIES" ]; then
  echo "No libraries to install"
else
  IFS=',' read -ra LIB_NAME <<<"$LIBRARIES"
  for i in "${LIB_NAME[@]}"; do
    arduino-cli lib install "$(trim "$i")" || {
      exit 1
    }
  done
fi

mkdir --parents "$LIBRARIES_PATH"

# Replace the released libraries by their repository version
if [ "${#LIB_REPOS[@]}" -gt 0 ]; then
  LIB_CLONES_PATH=$(mktemp --directory)
  readonly LIB_CLONES_PATH
  # Library name -> clone path
  declare -A LIB_CLONES

  for lib_repo in "${LIB_REPOS[@]}"; do
    read -r repo pr <<<"$lib_repo"
    clone_path="$LIB_CLONES_PATH/${repo#*/}"
    gh repo clone "$repo" "$clone_path" -- --recurse-submodules || {
      exit 1
    }
    if [ -n "$pr" ]; then
      echo "Checking out $repo PR #$pr..."
      (cd "$clone_path" && gh pr checkout "$pr" && git submodule update --init --recursive) || {
        exit 1
      }
    fi
    if [ ! -f "$clone_path/library.properties" ]; then
      echo -e "\e[31;1m$repo is not an Arduino library!\e[0m"
      exit 1
    fi
    LIB_CLONES["$(library_property "$clone_path" name)"]="$clone_path"
  done

  # Install missing dependencies first: arduino-cli could overwrite the repository versions
  for clone_path in "${LIB_CLONES[@]}"; do
    IFS=',' read -ra depends <<<"$(library_property "$clone_path" depends)"
    for i in "${depends[@]}"; do
      # Remove the optional version constraint: "name (>=1.0.0)"
      name=$(trim "${i%%(*}")
      if [ -n "$name" ] && [ -z "${LIB_CLONES[$name]}" ] && ! installed_library_path "$name" >/dev/null; then
        arduino-cli lib install "$name" || {
          exit 1
        }
      fi
    done
  done

  for name in "${!LIB_CLONES[@]}"; do
    clone_path="${LIB_CLONES[$name]}"
    if released_path=$(installed_library_path "$name"); then
      rm --recursive --force "$released_path"
    fi
    mv "$clone_path" "$LIBRARIES_PATH/" || {
      exit 1
    }
    echo "Using $name from repository: $(git -C "$LIBRARIES_PATH/${clone_path##*/}" log -1 --format='%h %s')"
  done
fi

# Symlink the library that needs to be built in the sketchbook
ln --symbolic "$GITHUB_WORKSPACE" "$LIBRARIES_PATH/." || {
  exit 1
}


SCRIPT_PATH="$CORE_VERSION_PATH/CI/build"
EXAMPLES_PATH="examples"

# Is it the STM32 core to build ?
if [ -d "$GITHUB_WORKSPACE/cores" ] && [ -d "$GITHUB_WORKSPACE/variants" ]; then
  # Symlink core
  rm --recursive "${CORE_PATH:?}/"*
  ln --symbolic "$GITHUB_WORKSPACE" "$CORE_VERSION_PATH" || {
    exit 1
  }
  EXAMPLES_PATH="$SCRIPT_PATH/examples"
else
  # Ensure to have the latest script version
  wget --no-verbose -O "$SCRIPT_PATH/arduino-cli.py" https://github.com/stm32duino/Arduino_Core_STM32/raw/main/CI/build/arduino-cli.py
  if [ ! -d "$EXAMPLES_PATH" ]; then
    echo -e "\e[33;1mNo example to compile for this repository!\e[0m"
    echo -e "\e[33;1mFallback to Arduino libraries folder...\e[0m"
    EXAMPLES_PATH="$LIBRARIES_PATH"
  fi
fi

# Create file of all examples to build
find "$EXAMPLES_PATH" -name '*.ino' -exec dirname {} + | uniq >"$EXAMPLES_FILE.bak"
if ! grep -e "$EXAMPLE_PATTERN" "$EXAMPLES_FILE.bak" >"$EXAMPLES_FILE" 2>&1; then
  echo -e "\e[31;1mFailed to find example!\e[0m"
  exit 1
fi

# Check if arduino-cli.py available
if [ ! -f "$SCRIPT_PATH/arduino-cli.py" ]; then
  echo -e "\e[31;1marduino-cli.py could not be found!\e[0m"
  exit 1
fi

# Check if arduino-cli.py manages url argument
if grep "args.url" "$SCRIPT_PATH/arduino-cli.py" >/dev/null 2>&1; then
  options+=(--url "$EFFECTIVE_ADDITIONAL_URL")
fi

if [ -n "$BOARDS_PATTERN" ]; then
  options+=(-b "$BOARDS_PATTERN")
fi

if [ -n "$CUSTOM_CONFIG" ]; then
  if [ ! -f "$CUSTOM_CONFIG" ]; then
    echo -e "\e[33;1m${CUSTOM_CONFIG} could not be found!\e[0m"
    echo -e "\e[33;1mFallback to default configuratuion...\e[0m"
  else
    options+=(--config "$CUSTOM_CONFIG")
  fi
fi

# Build all examples
python3 "$SCRIPT_PATH/arduino-cli.py" "${options[@]}" | tee "$OUTPUT_FILE"

exit "${PIPESTATUS[0]}"
