#!/usr/bin/env bash
set -u

export LC_ALL=C

default_allowlist="MIT Apache-2.0 BSD-2-Clause BSD-3-Clause ISC"
root="$PWD"
allow_arg=""
allow_file_arg=""
have_allow=0
have_allow_file=0
allowlist_raw=""
allowlist_key=" "
violations=0
found_manifest=0
records=""
expr_left=""
expr_right=""
unwrapped=""

usage() {
  cat <<'EOF'
Usage: scripts/license-check.sh [--root DIR] [--allow "SPDX SPDX ..."]
                                [--allow-file FILE] [--help|-h]

Detect and check every ecosystem in this order: Rust, Python, TypeScript.
The default root is the current directory.

Allowlist resolution uses --allow, then --allow-file, then the root's
.license-allowlist file, then this default:
  MIT Apache-2.0 BSD-2-Clause BSD-3-Clause ISC
An allowlist file has one SPDX id per line; blank lines and # comments are
ignored. SPDX ids are compared case-insensitively. OR, AND, parentheses, /
as OR, and WITH are supported. A WITH exception must itself be in the
allowlist, and its associated license expression must also be allowed.

Inputs read per ecosystem, without network access:
  Rust: Cargo.toml detects the ecosystem. Cargo.lock supplies dependency
    names, versions, and sources. Registry package licenses come from
    CARGO_HOME/registry/src (default ~/.cargo), or root/vendor/<name>/Cargo.toml
    or root/vendor/<name>-<version>/Cargo.toml. Workspace packages without a
    source are skipped. Cargo.lock is required.
  Python: pyproject.toml [project] dependencies and root requirements*.txt,
    including -r includes, supply names. Installed *.dist-info/METADATA files
    supply License-Expression, License, or License classifiers. Set
    LICENSE_CHECK_PYTHON_PATH to a colon-separated list of site-packages
    directories to override local site-packages discovery.
  TypeScript: package.json detects the ecosystem and requires
    package-lock.json. LockfileVersion 2 or 3 packages entries supply licenses;
    the root entry and linked entries are skipped.

Exit codes: 0 all licenses allowed, 1 disallowed or unknown license,
2 usage, configuration, missing tool, or unsupported input error.

Offline fixtures: point --root at the fixture, CARGO_HOME at a fixture Cargo
home, and LICENSE_CHECK_PYTHON_PATH at fixture site-packages directories.
TypeScript fixtures need only package-lock.json. No registry is contacted.
EOF
}

config_error() {
  printf 'license-check: %s\n' "$1" >&2
  exit 2
}

trim() {
  printf '%s' "$1" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

load_allow_file() {
  local file="$1"
  local line
  local count=0

  [ -f "$file" ] || config_error "allowlist file not found: $file"
  [ -r "$file" ] || config_error "allowlist file is not readable: $file"
  allowlist_raw=""
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(trim "$line")"
    [ -n "$line" ] || continue
    case "$line" in
      *[[:space:]]*) config_error "allowlist file needs one SPDX id per line: $file" ;;
    esac
    allowlist_raw="$allowlist_raw $line"
    count=$((count + 1))
  done < "$file"
  [ "$count" -gt 0 ] || config_error "allowlist is empty: $file"
}

make_allowlist_key() {
  local id
  local upper

  allowlist_key=" "
  for id in $allowlist_raw; do
    upper="$(printf '%s' "$id" | tr '[:lower:]' '[:upper:]')"
    allowlist_key="$allowlist_key$upper "
  done
  [ "$allowlist_key" != " " ] || config_error "allowlist is empty"
}

unwrap_expression() {
  local expression="$1"
  local depth=0
  local i=0
  local ch
  local last

  unwrapped="$expression"
  [ "${#expression}" -ge 2 ] || return 1
  [ "${expression:0:1}" = "(" ] || return 1
  last=$((${#expression} - 1))
  [ "${expression:$last:1}" = ")" ] || return 1
  while [ "$i" -lt "${#expression}" ]; do
    ch="${expression:$i:1}"
    case "$ch" in
      '(') depth=$((depth + 1)) ;;
      ')')
        depth=$((depth - 1))
        if [ "$depth" -eq 0 ] && [ "$i" -ne "$last" ]; then
          return 1
        fi
        ;;
    esac
    i=$((i + 1))
  done
  [ "$depth" -eq 0 ] || return 1
  unwrapped="${expression:1:$((${#expression} - 2))}"
  return 0
}

split_expression() {
  local expression="$1"
  local operator=" $2 "
  local depth=0
  local found=-1
  local i=0
  local ch
  local width=$((${#operator}))

  expr_left=""
  expr_right=""
  while [ "$i" -lt "${#expression}" ]; do
    ch="${expression:$i:1}"
    case "$ch" in
      '(')
        depth=$((depth + 1))
        ;;
      ')')
        depth=$((depth - 1))
        [ "$depth" -ge 0 ] || return 2
        ;;
      *)
        if [ "$depth" -eq 0 ] && [ "$found" -lt 0 ] &&
          [ "${expression:$i:$width}" = "$operator" ]; then
          found="$i"
        fi
        ;;
    esac
    i=$((i + 1))
  done
  [ "$depth" -eq 0 ] || return 2
  [ "$found" -ge 0 ] || return 1
  expr_left="$(trim "${expression:0:$found}")"
  expr_right="$(trim "${expression:$((found + width))}")"
  return 0
}

has_with_operator() {
  local tokenized

  tokenized=" $(printf '%s' "$1" | sed -E 's/[()]/ /g') "
  case "$tokenized" in
    *' WITH '*) return 0 ;;
  esac
  return 1
}

license_allowed() {
  local expression
  local status
  local left
  local right
  local left_status
  local right_status

  expression="$(printf '%s' "$1" | sed -E 's|/| OR |g; s/[[:space:]]+/ /g' | tr '[:lower:]' '[:upper:]')"
  expression="$(trim "$expression")"
  while unwrap_expression "$expression"; do
    expression="$(trim "$unwrapped")"
  done
  [ -n "$expression" ] || return 1

  split_expression "$expression" OR
  status=$?
  if [ "$status" -eq 0 ]; then
    left="$expr_left"
    right="$expr_right"
    license_allowed "$left"
    left_status=$?
    [ "$left_status" -ne 2 ] || return 2
    license_allowed "$right"
    right_status=$?
    [ "$right_status" -ne 2 ] || return 2
    if [ "$left_status" -eq 0 ] || [ "$right_status" -eq 0 ]; then
      return 0
    fi
    return 1
  fi
  [ "$status" -ne 2 ] || return 1

  split_expression "$expression" AND
  status=$?
  if [ "$status" -eq 0 ]; then
    left="$expr_left"
    right="$expr_right"
    license_allowed "$left"
    left_status=$?
    [ "$left_status" -ne 2 ] || return 2
    license_allowed "$right"
    right_status=$?
    [ "$right_status" -ne 2 ] || return 2
    if [ "$left_status" -eq 0 ] && [ "$right_status" -eq 0 ]; then
      return 0
    fi
    return 1
  fi
  [ "$status" -ne 2 ] || return 1

  split_expression "$expression" WITH
  status=$?
  if [ "$status" -eq 0 ]; then
    left="$expr_left"
    right="$expr_right"
    case "$right" in
      ''|[!A-Z0-9]*|*[!A-Z0-9.-]*|OR|AND|WITH) return 2 ;;
    esac
    license_allowed "$left"
    status=$?
    [ "$status" -ne 2 ] || return 2
    [ "$status" -eq 0 ] || return 1
    case "$allowlist_key" in
      *" $right "*) return 0 ;;
    esac
    return 1
  fi
  [ "$status" -ne 2 ] || return 1

  if has_with_operator "$expression"; then
    return 2
  fi
  case "$expression" in
    *' '*|*'('*|*')'*) return 1 ;;
  esac
  case "$allowlist_key" in
    *" $expression "*) return 0 ;;
  esac
  return 1
}

check_license() {
  local ecosystem="$1"
  local name="$2"
  local version="$3"
  local license="$4"
  local package="$name"
  local upper

  [ -z "$version" ] || package="$package $version"
  upper="$(printf '%s' "$license" | tr '[:lower:]' '[:upper:]')"
  if [ -z "$license" ] || [ "$upper" = UNKNOWN ]; then
    printf 'license-check: %s %s: license UNKNOWN\n' "$ecosystem" "$package" >&2
    violations=$((violations + 1))
  elif ! license_allowed "$license"; then
    printf 'license-check: %s %s: license %s is not in the allowlist\n' \
      "$ecosystem" "$package" "$license" >&2
    violations=$((violations + 1))
  fi
}

cargo_lock_packages() {
  awk '
    function clean_value(line) {
      sub(/^[^=]*=[[:space:]]*/, "", line)
      if (substr(line, 1, 1) == "\"") {
        sub(/^"/, "", line)
        sub(/".*$/, "", line)
      } else {
        sub(/[[:space:]]+#.*$/, "", line)
        sub(/[[:space:]]+$/, "", line)
      }
      return line
    }
    function emit() {
      if (block && source != "") printf "%s\t%s\t%s\n", name, version, source
    }
    /^[[:space:]]*\[\[package\]\][[:space:]]*$/ {
      emit()
      block = 1
      name = ""
      version = ""
      source = ""
      next
    }
    block && /^[[:space:]]*name[[:space:]]*=/ { name = clean_value($0); next }
    block && /^[[:space:]]*version[[:space:]]*=/ { version = clean_value($0); next }
    block && /^[[:space:]]*source[[:space:]]*=/ { source = clean_value($0); next }
    END { emit() }
  ' "$root/Cargo.lock"
}

manifest_license() {
  awk '
    /^[[:space:]]*\[/ {
      in_package = ($0 ~ /^[[:space:]]*\[package\][[:space:]]*$/)
      next
    }
    in_package && /^[[:space:]]*license[[:space:]]*=/ {
      line = $0
      sub(/^[^=]*=[[:space:]]*/, "", line)
      if (substr(line, 1, 1) == "\"") {
        sub(/^"/, "", line)
        sub(/".*$/, "", line)
        print line
        exit
      }
    }
  ' "$1"
}

rust_package_license() {
  local name="$1"
  local version="$2"
  local source="$3"
  local cargo_home="${CARGO_HOME:-}"
  local candidate
  local license

  for candidate in "$root/vendor/$name/Cargo.toml" "$root/vendor/$name-$version/Cargo.toml"; do
    if [ -f "$candidate" ]; then
      license="$(manifest_license "$candidate")"
      if [ -n "$license" ]; then
        printf '%s\n' "$license"
        return 0
      fi
    fi
  done

  if [ -z "$cargo_home" ] && [ -n "${HOME:-}" ]; then
    cargo_home="$HOME/.cargo"
  fi
  case "$source" in
    registry+*)
      if [ -n "$cargo_home" ]; then
        for candidate in "$cargo_home"/registry/src/*/"$name-$version"/Cargo.toml; do
          [ -f "$candidate" ] || continue
          license="$(manifest_license "$candidate")"
          if [ -n "$license" ]; then
            printf '%s\n' "$license"
            return 0
          fi
        done
      fi
      ;;
  esac
  printf 'UNKNOWN\n'
}

run_rust() {
  local name version source license
  local count=0

  if [ ! -f "$root/Cargo.lock" ]; then
    printf 'license-check: rust requires Cargo.lock when Cargo.toml exists\n' >&2
    return 2
  fi
  records="$(cargo_lock_packages)"
  while IFS=$'\t' read -r name version source; do
    [ -n "$name" ] || continue
    count=$((count + 1))
    license="$(rust_package_license "$name" "$version" "$source")"
    check_license rust "$name" "$version" "$license"
  done <<EOF_RUST
$records
EOF_RUST
  printf 'license-check: rust: %d packages checked\n' "$count"
}

python_dependency_records() {
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'license-check: python3 is required for Python metadata\n' >&2
    return 2
  fi
  python3 - "$root" <<'PY'
import ast
import glob
import os
import re
import site
import sys
import sysconfig
from email.parser import Parser

root = sys.argv[1]
name_pattern = re.compile(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)")


def canonical(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def without_comment(line):
    quote = None
    escaped = False
    for index, char in enumerate(line):
        if escaped:
            escaped = False
        elif char == "\\" and quote == '"':
            escaped = True
        elif char in "'\"":
            if quote == char:
                quote = None
            elif quote is None:
                quote = char
        elif char == "#" and quote is None:
            return line[:index]
    return line


def requirement_name(line):
    match = name_pattern.match(line)
    return match.group(1) if match else None


names = []
seen_names = set()
active_files = set()
seen_files = set()


def add_requirement(line):
    name = requirement_name(line)
    if name is None:
        return
    key = canonical(name)
    if key not in seen_names:
        seen_names.add(key)
        names.append(name)


def read_requirements(path):
    path = os.path.abspath(path)
    if path in active_files or path in seen_files:
        return
    active_files.add(path)
    seen_files.add(path)
    logical = []
    pending = ""
    with open(path, encoding="utf-8") as source:
        for raw in source:
            line = without_comment(raw).strip()
            if not line:
                continue
            if line.endswith("\\"):
                pending += line[:-1] + " "
                continue
            logical.append(pending + line)
            pending = ""
    if pending:
        logical.append(pending)
    for line in logical:
        include = None
        if line.startswith("-r "):
            include = line[3:].strip()
        elif line.startswith("--requirement "):
            include = line.split(None, 1)[1].strip()
        elif line.startswith("--requirement="):
            include = line.split("=", 1)[1].strip()
        elif line.startswith("-r") and len(line) > 2:
            include = line[2:].strip()
        if include is not None:
            include = include.strip("'\"")
            read_requirements(os.path.join(os.path.dirname(path), include))
        elif not line.startswith("-"):
            add_requirement(line)
    active_files.remove(path)


def pyproject_dependencies(path):
    with open(path, encoding="utf-8") as source:
        lines = source.readlines()
    in_project = False
    index = 0
    while index < len(lines):
        stripped = without_comment(lines[index]).strip()
        if stripped.startswith("["):
            in_project = stripped == "[project]"
        elif in_project and re.match(r"^dependencies\s*=", stripped):
            text = stripped.split("=", 1)[1].strip()
            while text.count("[") > text.count("]"):
                index += 1
                if index >= len(lines):
                    raise ValueError("unterminated project dependencies array")
                text += " " + without_comment(lines[index]).strip()
            value = ast.literal_eval(text)
            if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
                raise ValueError("project dependencies must be an array of strings")
            return value
        index += 1
    return []


def search_directories():
    if "LICENSE_CHECK_PYTHON_PATH" in os.environ:
        return [item for item in os.environ["LICENSE_CHECK_PYTHON_PATH"].split(":") if item]
    result = []
    paths = sysconfig.get_paths()
    for key in ("purelib", "platlib"):
        if paths.get(key):
            result.append(paths[key])
    if hasattr(site, "getsitepackages"):
        result.extend(site.getsitepackages())
    result.append(site.getusersitepackages())
    return result


def metadata_index():
    result = {}
    for directory in search_directories():
        if not os.path.isdir(directory):
            continue
        for entry in sorted(os.listdir(directory)):
            if not entry.endswith(".dist-info"):
                continue
            path = os.path.join(directory, entry, "METADATA")
            if not os.path.isfile(path):
                continue
            with open(path, encoding="utf-8", errors="replace") as source:
                metadata = Parser().parse(source)
            name = metadata.get("Name", "")
            if not name:
                continue
            key = canonical(name)
            if key not in result:
                result[key] = (name, metadata)
    return result


def clean(value):
    return " ".join(value.split()) if value else ""


def metadata_license(metadata):
    expression = clean(metadata.get("License-Expression", ""))
    if expression:
        return expression
    legacy = clean(metadata.get("License", ""))
    classifier_map = {
        "mit license": "MIT",
        "apache software license": "Apache-2.0",
        "bsd license": "BSD-3-Clause",
        "isc license (iscl)": "ISC",
    }
    if legacy:
        return classifier_map.get(legacy.lower(), legacy)
    for classifier in metadata.get_all("Classifier", []):
        tail = clean(classifier).split("::")[-1].strip()
        if tail.lower() in classifier_map:
            return classifier_map[tail.lower()]
    return "UNKNOWN"


def output(value):
    return clean(value).replace("\t", " ")


try:
    pyproject = os.path.join(root, "pyproject.toml")
    if os.path.isfile(pyproject):
        for dependency in pyproject_dependencies(pyproject):
            add_requirement(dependency)
    for requirements in sorted(glob.glob(os.path.join(root, "requirements*.txt"))):
        if os.path.isfile(requirements):
            read_requirements(requirements)
    installed = metadata_index()
    for requested in names:
        item = installed.get(canonical(requested))
        if item is None:
            print("%s\t\tUNKNOWN" % output(requested))
            continue
        name, metadata = item
        print("%s\t%s\t%s" % (
            output(name),
            output(metadata.get("Version", "")),
            output(metadata_license(metadata)),
        ))
except Exception as error:
    print("license-check: python input error: %s" % error, file=sys.stderr)
    sys.exit(2)
PY
}

run_python() {
  local name version license
  local count=0

  if ! records="$(python_dependency_records)"; then
    return 2
  fi
  while IFS=$'\t' read -r name version license; do
    [ -n "$name" ] || continue
    count=$((count + 1))
    check_license python "$name" "$version" "$license"
  done <<EOF_PYTHON
$records
EOF_PYTHON
  printf 'license-check: python: %d packages checked\n' "$count"
}

typescript_dependency_records() {
  if ! command -v node >/dev/null 2>&1; then
    printf 'license-check: node is required to read package-lock.json\n' >&2
    return 2
  fi
  node - "$root/package-lock.json" <<'JS'
const fs = require("fs");
const path = process.argv[2];
let lock;
try {
  lock = JSON.parse(fs.readFileSync(path, "utf8"));
} catch (error) {
  console.error("license-check: typescript cannot read package-lock.json: " + error.message);
  process.exit(2);
}
if (!lock || (lock.lockfileVersion !== 2 && lock.lockfileVersion !== 3) ||
    !lock.packages || typeof lock.packages !== "object") {
  console.error("license-check: typescript requires lockfileVersion 2 or 3 with a packages map");
  process.exit(2);
}
function clean(value) {
  return String(value).replace(/[\t\r\n]+/g, " ").trim();
}
for (const key of Object.keys(lock.packages).sort()) {
  if (key === "") continue;
  const info = lock.packages[key];
  if (!info || info.link === true) continue;
  const marker = "node_modules/";
  const position = key.lastIndexOf(marker);
  if (position < 0) continue;
  const name = key.slice(position + marker.length);
  if (!name) continue;
  let license = "";
  if (typeof info.license === "string") {
    license = info.license;
  } else if (info.license && typeof info.license.type === "string") {
    license = info.license.type;
  } else if (Array.isArray(info.licenses)) {
    license = info.licenses.filter(function (item) {
      return item && typeof item.type === "string";
    }).map(function (item) {
      return item.type;
    }).join(" OR ");
  }
  process.stdout.write(clean(name) + "\t" + clean(info.version || "") + "\t" +
    (clean(license) || "UNKNOWN") + "\n");
}
JS
}

run_typescript() {
  local name version license
  local count=0

  if [ ! -f "$root/package-lock.json" ]; then
    printf 'license-check: typescript requires package-lock.json when package.json exists\n' >&2
    return 2
  fi
  if ! records="$(typescript_dependency_records)"; then
    return 2
  fi
  while IFS=$'\t' read -r name version license; do
    [ -n "$name" ] || continue
    count=$((count + 1))
    check_license typescript "$name" "$version" "$license"
  done <<EOF_TYPESCRIPT
$records
EOF_TYPESCRIPT
  printf 'license-check: typescript: %d packages checked\n' "$count"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root)
      [ "$#" -ge 2 ] || config_error "--root needs a directory"
      root="$2"
      shift 2
      ;;
    --root=*)
      root="${1#--root=}"
      shift
      ;;
    --allow)
      [ "$#" -ge 2 ] || config_error "--allow needs SPDX ids"
      allow_arg="$2"
      have_allow=1
      shift 2
      ;;
    --allow=*)
      allow_arg="${1#--allow=}"
      have_allow=1
      shift
      ;;
    --allow-file)
      [ "$#" -ge 2 ] || config_error "--allow-file needs a path"
      allow_file_arg="$2"
      have_allow_file=1
      shift 2
      ;;
    --allow-file=*)
      allow_file_arg="${1#--allow-file=}"
      have_allow_file=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      config_error "unknown option: $1"
      ;;
  esac
done

[ -n "$root" ] || config_error "--root needs a non-empty directory"
[ -d "$root" ] || config_error "root is not a directory: $root"
root="$(cd "$root" && pwd -P)" || config_error "cannot resolve root: $root"

if [ "$have_allow" -eq 1 ]; then
  allowlist_raw="$allow_arg"
elif [ "$have_allow_file" -eq 1 ]; then
  load_allow_file "$allow_file_arg"
elif [ -f "$root/.license-allowlist" ]; then
  load_allow_file "$root/.license-allowlist"
else
  allowlist_raw="$default_allowlist"
fi
make_allowlist_key

if [ -f "$root/Cargo.toml" ]; then
  found_manifest=1
  run_rust
  status=$?
  [ "$status" -eq 0 ] || exit "$status"
fi

python_detected=0
if [ -f "$root/pyproject.toml" ]; then
  python_detected=1
else
  for requirements_path in "$root"/requirements*.txt; do
    if [ -f "$requirements_path" ]; then
      python_detected=1
      break
    fi
  done
fi
if [ "$python_detected" -eq 1 ]; then
  found_manifest=1
  run_python
  status=$?
  [ "$status" -eq 0 ] || exit "$status"
fi

if [ -f "$root/package.json" ]; then
  found_manifest=1
  run_typescript
  status=$?
  [ "$status" -eq 0 ] || exit "$status"
fi

if [ "$found_manifest" -eq 0 ]; then
  config_error "no supported manifest found (Cargo.toml, pyproject.toml, requirements*.txt, or package.json)"
fi

if [ "$violations" -gt 0 ]; then
  exit 1
fi
exit 0
