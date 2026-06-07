import '/usr/local/share/just/shared.just'

default:
    just --list id

id_floor := '$((0x27000000))' # "Random" starting point in the hopes of avoiding conflicts.
id_range := '$((0x00010000))'
id_count := '$((0x00000100))' # Amount of subids that will be assigned (also serves as the maximum user limit)

[script]
printslots page='0' pageSize='16':
    set -euo pipefail

    printf "Index From          To\n"

    start_idx=$(({{ page }} * {{ pageSize }}))
    range_warned=false
    for (( i = 0; i < {{ pageSize }}; i++ )); do
      idx=$((start_idx + i))
      start_id=$(( {{ id_floor }} + (idx * {{ id_range }}) ))
      end_id=$(( start_id + {{ id_range }} - 1 ))

      if [ "$idx" -ge "{{ id_count }}" ] && [ "$range_warned" == "false" ]; then
        echo "Warning: Starting from here, the ids are out of the defined range."
        range_warned=true
      fi

      printf "%4u: %10u to %10u\n" "$idx" "$start_id" "$end_id"
    done

[script]
findrange:
    set -euo pipefail

    check_file_availability() {
      local file=$1
      local slot_start=$2
      local slot_size=$3
      local slot_end=$((slot_start + slot_size - 1))
      local is_occupied=0

      if [ ! -f "$file" ]; then return 0; fi

      local id_ceil=$(({{ id_floor }} + {{ id_count }} * {{ id_range }}))
      while IFS=: read -r owner entry_start entry_size; do
        [[ -z "$owner" || "$owner" =~ ^# ]] && continue

        local entry_end=$((entry_start + entry_size - 1))

        if [ "$slot_start" -le "$entry_end" ] && [ "$slot_end" -ge "$entry_start" ]; then
          is_occupied=1
        fi

        local offset=$((entry_start - {{ id_floor }}))
        if [ "$entry_start" -ge "{{ id_floor }}" ] && [ "$entry_end" -lt "$id_ceil" ]; then
          if (( offset % {{ id_range }} != 0 )) || (( entry_size % {{ id_range }} != 0 )); then
            echo "Warning: Entry '$owner' in $file ($entry_start:$entry_size) is not slot-aligned."
            echo "Fix: Manually edit $file to align ranges to multiples of {{ id_range }} starting from {{ id_floor }}. Use 'just id printslots <page=0>' for guidance."
          fi
        fi
      done < "$file"

      return $is_occupied
    }

    id_start=-1

    for (( i = 0; i < {{ id_count }}; i++ )); do
      current_start=$(( {{ id_floor }} + (i * {{ id_range }}) ))

      check_file_availability "/etc/subuid" "$current_start" {{ id_range }}
      uid_busy=$?

      check_file_availability "/etc/subgid" "$current_start" {{ id_range }}
      gid_busy=$?

      if [ "$uid_busy" -eq 0 ] && [ "$gid_busy" -eq 0 ]; then
        id_start=$current_start
        break
      elif [ "$uid_busy" -ne "$gid_busy" ]; then
        echo "Warning: Slot $current_start is inconsistent (UID Busy: $uid_busy, GID Busy: $gid_busy). Continuing..."
      fi
    done

    if [ "$id_start" -eq -1 ]; then
      echo "Error: No free synchronized slots found within allocated ids."
      exit 1
    fi

    id_end=$(( id_start + {{ id_range }} - 1 ))
    echo "$id_start-$id_end"
