#!/usr/bin/env bash

# Prevent Git Bash/MSYS from rewriting Azure resource IDs passed to native commands.
export MSYS_NO_PATHCONV=1

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_ENV_FILE="${PROJECT_ROOT}/.env"

load_project_env() {
  local -A overrides=()
  local name

  for name in "$@"; do
    if [[ -v "$name" ]]; then
      overrides["$name"]="${!name}"
    fi
  done

  if [[ -f "$PROJECT_ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$PROJECT_ENV_FILE"
    set +a
  fi

  for name in "$@"; do
    if [[ -v "overrides[$name]" ]]; then
      printf -v "$name" '%s' "${overrides[$name]}"
      export "$name"
    fi
  done
}

persist_env_value() {
  local key="$1"
  local value="$2"
  local quoted_value
  local temp_file

  if [[ ! "$key" =~ ^[A-Z_][A-Z0-9_]*$ || -z "$value" ||
        "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    printf 'Refusing to persist invalid environment value for %s.\n' "$key" >&2
    return 2
  fi

  printf -v quoted_value '%q' "$value"
  temp_file="$(mktemp "${PROJECT_ENV_FILE}.XXXXXX")"
  if [[ -f "$PROJECT_ENV_FILE" ]]; then
    if ! ENV_KEY="$key" ENV_VALUE="$quoted_value" awk '
      BEGIN {
        key = ENVIRON["ENV_KEY"]
        value = ENVIRON["ENV_VALUE"]
        pattern = "^[[:space:]]*(export[[:space:]]+)?" key "="
        found = 0
      }
      $0 ~ pattern {
        if (!found) {
          printf "%s=%s\n", key, value
          found = 1
        }
        next
      }
      { print }
      END {
        if (!found) {
          printf "%s=%s\n", key, value
        }
      }
    ' "$PROJECT_ENV_FILE" >"$temp_file"; then
      rm -f "$temp_file"
      return 1
    fi
  else
    printf '%s=%s\n' "$key" "$quoted_value" >"$temp_file"
  fi

  mv -f "$temp_file" "$PROJECT_ENV_FILE"
}
