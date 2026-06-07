import 'shared.just'

rg := require('rg')

[no-cd]
[script]
pmd path='.':
    set -euo pipefail

    {{ rg }} --files --hidden --glob '!.git/*' {{ path }} 2>/dev/null | while read -r file; do
      if [ -f "$file" ]; then
        filename=$(basename "$file")
        extension="${file##*.}"

        if [[ "$extension" == "$file" ]]; then
          extension=""
        fi

        echo "### $filename"
        echo "_${file}_"
        echo "\`\`\`$extension"
        cat "$file"
        echo "\`\`\`"
        echo ""
        echo ""
      fi
    done
