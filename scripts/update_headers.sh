#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

camel_to_snake() {
    local input="$1"
    echo "$input" \
        | sed -E 's/([A-Z]+)([A-Z][a-z])/\1_\2/g' \
        | sed -E 's/([a-z0-9])([A-Z])/\1_\2/g' \
        | tr '[:upper:]' '[:lower:]'
}

snake_to_camel() {
    local input="$1"
    awk -v value="$input" 'BEGIN {
        n = split(value, parts, "_")
        for (i = 1; i <= n; i++) {
            if (parts[i] == "") continue
            printf "%s%s", toupper(substr(parts[i], 1, 1)), substr(parts[i], 2)
        }
        printf "\n"
    }'
}

folder_path="$(pwd)"
echo "Start processing Fast-DDS headers in $folder_path"

# ----------------------------------------------------------------
# Helper: patch a Fast-DDS generated message header (adds <memory>,
# SharedPtr / ConstSharedPtr / UniquePtr aliases, and #include PubSubTypes).
# Does NOT inject std::enable_shared_from_this so fixed-size plain types
# remain trivially copyable for zero-copy SHM loans.
# ----------------------------------------------------------------
patch_message_header() {
    local file_path="$1"
    local class_name="$2"
    local pubsub_ext="$3" # "hpp" (v4) or "h" (v2)
    local file_content
    file_content="$(cat "$file_path")"

    if echo "$file_content" | grep -q "#include \"${class_name}PubSubTypes\.${pubsub_ext}\""; then
        return 0
    fi

    file_content="$(printf '%s\n' "$file_content" | awk '
        BEGIN { inserted = 0; seen_memory = 0 }
        /#include <memory>/ {
            if (!seen_memory) { print; seen_memory = 1 }
            next
        }
        /#include/ && !inserted && !seen_memory {
            print "#include <memory>"
            inserted = 1
            seen_memory = 1
        }
        { print }
        END {
            if (!seen_memory) print "#include <memory>"
        }
    ')"

    local boundary_pattern="(^|[[:space:]])class[[:space:]]+${class_name}([^[:alnum:]_]|$)"
    file_content="$(printf '%s\n' "$file_content" | awk \
        -v sp="    using SharedPtr = std::shared_ptr<${class_name}>;" \
        -v csp="    using ConstSharedPtr = std::shared_ptr<const ${class_name}>;" \
        -v up="    using UniquePtr = std::unique_ptr<${class_name}>;" \
        -v pattern="$boundary_pattern" '
        ($0 ~ pattern) && !done { p = 1 }
        p && /public:/ {
            print
            print sp
            print csp
            print up
            p = 0
            done = 1
            next
        }
        { print }
    ')"

    printf '%s\n#include "%sPubSubTypes.%s"\n' "$file_content" "$class_name" "$pubsub_ext" > "$file_path"
}

write_snake_wrapper() {
    local directory_path="$1"
    local class_name="$2"
    local pubsub_ext="$3"
    local snake_name directory_name parent_path parent_directory_path include_guard pubsub_file include_target

    snake_name="$(camel_to_snake "$class_name")"
    directory_name="$(basename "$directory_path")"
    parent_path="$(dirname "$directory_path")"
    parent_directory_path="$(basename "$parent_path")"
    include_guard="$(echo "${parent_directory_path}__${directory_name}__${snake_name}.hpp" | tr '[:lower:]' '[:upper:]' | tr '/' '_' | tr '.' '_')"
    pubsub_file="${directory_path}/${class_name}PubSubTypes.${pubsub_ext}"

    if grep -qE "(class|struct)[[:space:]]+${class_name}PubSubType([^[:alnum:]_]|$)" "$pubsub_file" 2>/dev/null; then
        cat > "${directory_path}/${snake_name}.hpp" <<EOF
#ifndef ${include_guard}
#define ${include_guard}

#include "${class_name}PubSubTypes.${pubsub_ext}"

template <typename T>
struct ParentTypeTraits;

template <>
struct ParentTypeTraits<${parent_directory_path}::${directory_name}::${class_name}> {
    using Type = ${parent_directory_path}::${directory_name}::${class_name}PubSubType;
};

#endif  // ${include_guard}
EOF
    else
        if [ "$pubsub_ext" = "hpp" ]; then
            include_target="${class_name}_fastdds.hpp"
        else
            include_target="${class_name}.${pubsub_ext}"
        fi
        cat > "${directory_path}/${snake_name}.hpp" <<EOF
#ifndef ${include_guard}
#define ${include_guard}

#include "${include_target}"

#endif  // ${include_guard}
EOF
    fi
}

# ----------------------------------------------------------------
# Pass 1A: Fast-DDS-Gen v4 (*.hpp + *PubSubTypes.hpp + *CdrAux.hpp/.ipp)
# Rename PascalCase <Class>.hpp -> <Class>_fastdds.hpp so snake_case
# <class>.hpp wrappers never collide on case-insensitive filesystems (macOS).
# ----------------------------------------------------------------
find "$folder_path" -type f -name "*PubSubTypes.hpp" | while read -r pubsub_path; do
    directory_path="$(dirname "$pubsub_path")"
    class_name="$(basename "$pubsub_path" "PubSubTypes.hpp")"
    orig_hpp="${directory_path}/${class_name}.hpp"
    fastdds_hpp="${directory_path}/${class_name}_fastdds.hpp"

    if [ -f "$orig_hpp" ] && ! grep -q "struct ParentTypeTraits" "$orig_hpp" 2>/dev/null; then
        mv "$orig_hpp" "$fastdds_hpp"
    fi

    if [ -f "$fastdds_hpp" ]; then
        patch_message_header "$fastdds_hpp" "$class_name" "hpp"
        write_snake_wrapper "$directory_path" "$class_name" "hpp"
        echo "Processed Fast-DDS v4 header: ${class_name}_fastdds.hpp"
    fi
done

# Rewrite #include ".../<Class>.hpp" -> #include ".../<Class>_fastdds.hpp"
# in all generated v4 files (*_fastdds.hpp, *PubSubTypes.hpp/.cxx, *CdrAux.hpp/.ipp, *TypeObjectSupport.hpp/.cxx)
generated_root="$(dirname "$folder_path")"
find "$folder_path" -type f \( -name "*_fastdds.hpp" -o -name "*PubSubTypes.hpp" -o -name "*PubSubTypes.cxx" -o -name "*CdrAux.hpp" -o -name "*CdrAux.ipp" -o -name "*TypeObjectSupport.hpp" -o -name "*TypeObjectSupport.cxx" \) | while read -r gen_file; do
    temp_file="$(mktemp)"
    changed=false
    directory_path="$(dirname "$gen_file")"

    while IFS= read -r line; do
        if [[ "$line" =~ ^([[:space:]]*#include[[:space:]]+\")([^\"]+/)?([^/\"\<]+)\.hpp(\".*)$ ]]; then
            include_prefix="${BASH_REMATCH[1]}"
            include_dir="${BASH_REMATCH[2]}"
            header_name="${BASH_REMATCH[3]}"
            include_suffix="${BASH_REMATCH[4]}"

            if [[ "$header_name" != *_fastdds && "$header_name" != *PubSubTypes && "$header_name" != *CdrAux && "$header_name" != *TypeObjectSupport ]]; then
                if [ -n "$include_dir" ]; then
                    pkg_name="${include_dir%%/*}"
                    candidate="${generated_root}/${include_dir}${header_name}_fastdds.hpp"
                    candidate_pkg_fastdds="${generated_root}/${pkg_name}/${include_dir}${header_name}_fastdds.hpp"
                    candidate_pkg_orig="${generated_root}/${pkg_name}/${include_dir}${header_name}.hpp"
                    candidate_alt="${folder_path}/${include_dir}${header_name}_fastdds.hpp"
                else
                    candidate="${directory_path}/${header_name}_fastdds.hpp"
                    candidate_pkg_fastdds=""
                    candidate_pkg_orig=""
                    candidate_alt=""
                fi

                # Also accept headers already installed with the message
                # packages (e.g. std_msgs/msg/Header_fastdds.hpp), given as a
                # colon-separated list in LWRCL_FASTDDS_INCLUDE_DIRS.
                candidate_installed=false
                if [ -n "$include_dir" ] && [ -n "${LWRCL_FASTDDS_INCLUDE_DIRS:-}" ]; then
                    IFS=':' read -r -a _lwrcl_inc_dirs <<< "${LWRCL_FASTDDS_INCLUDE_DIRS}"
                    for _inc in "${_lwrcl_inc_dirs[@]}"; do
                        if [ -n "$_inc" ] && [ -f "${_inc}/${include_dir}${header_name}_fastdds.hpp" ]; then
                            candidate_installed=true
                            break
                        fi
                    done
                fi

                if [ -f "$candidate" ] \
                    || { [ -n "$candidate_pkg_fastdds" ] && [ -f "$candidate_pkg_fastdds" ]; } \
                    || { [ -n "$candidate_pkg_orig" ] && [ -f "$candidate_pkg_orig" ]; } \
                    || { [ -n "$candidate_alt" ] && [ -f "$candidate_alt" ]; } \
                    || [ "$candidate_installed" = true ]; then
                    printf '%s%s%s_fastdds.hpp%s\n' "$include_prefix" "$include_dir" "$header_name" "$include_suffix" >> "$temp_file"
                    changed=true
                    continue
                fi
            fi
        fi
        printf '%s\n' "$line" >> "$temp_file"
    done < "$gen_file"

    if [ "$changed" = true ]; then
        mv "$temp_file" "$gen_file"
    else
        rm -f "$temp_file"
    fi
done

# ----------------------------------------------------------------
# Pass 1B: Legacy Fast-DDS-Gen v2 (*.h + *PubSubTypes.h) fallback
# ----------------------------------------------------------------
find "$folder_path" -type f -name "*.h" | while read -r file_path; do
    if [[ "$file_path" != *"PubSubTypes.h"* ]]; then
        file_name="$(basename "$file_path")"
        class_name="${file_name%.h}"
        directory_path="$(dirname "$file_path")"
        patch_message_header "$file_path" "$class_name" "h"
        write_snake_wrapper "$directory_path" "$class_name" "h"
        echo "Processed Fast-DDS v2 header: $file_name"
    fi
done

# ----------------------------------------------------------------
# Pass 2: Generate ROS 2 service wrapper headers (<srv>.hpp)
# ----------------------------------------------------------------
find "$folder_path" -type f -name "*_request.hpp" | while read -r request_file_path; do
    response_file_path="${request_file_path/_request.hpp/_response.hpp}"
    if [ -f "$response_file_path" ]; then
        base_name="${request_file_path%_request.hpp}.hpp"
        class_name="$(basename "$base_name" .hpp)"
        camel_class_name="$(snake_to_camel "$class_name")"
        directory_path="$(dirname "$base_name")"
        directory_name="$(basename "$directory_path")"
        parent_path="$(dirname "$directory_path")"
        parent_directory_path="$(basename "$parent_path")"
        include_guard="$(echo "${parent_directory_path}__${directory_name}__${class_name}.hpp" | tr '[:lower:]' '[:upper:]' | tr '/' '_' | tr '.' '_')"

        cat > "$base_name" <<EOF
#ifndef ${include_guard}
#define ${include_guard}

#include "${class_name}_request.hpp"
#include "${class_name}_response.hpp"

namespace ${parent_directory_path} {
  namespace ${directory_name} {
    struct ${camel_class_name} {
      using Request = ${parent_directory_path}::${directory_name}::${camel_class_name}_Request;
      using Response = ${parent_directory_path}::${directory_name}::${camel_class_name}_Response;
    };
  }
}

#endif  // ${include_guard}
EOF
        echo "Created service wrapper: $base_name"
    fi
done

# ----------------------------------------------------------------
# Pass 3: Expose IDL-generated members as ROS 2-style public fields.
# ----------------------------------------------------------------
if [ -f "$SCRIPT_DIR/expose_idl_members.py" ]; then
    PYTHON3_BIN="$(command -v python3 || command -v python || true)"
    if [ -n "$PYTHON3_BIN" ]; then
        echo "Running expose_idl_members.py (fastdds) on $folder_path"
        "$PYTHON3_BIN" "$SCRIPT_DIR/expose_idl_members.py" --mode fastdds "$folder_path"
    else
        echo "WARN: python3 not found; skipping expose_idl_members.py" >&2
    fi
fi
