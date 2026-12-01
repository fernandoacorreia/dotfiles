#!/bin/bash
# Claude Code statusline with powerline style and git status
# Uses nerd fonts and ANSI colors for rainbow effect
# Based on https://github.com/pchalasani/claude-code-tools/blob/main/scripts/statusline.sh

input=$(cat)

# One jq call validates the JSON and extracts every field, one per line.
# The model can be a string or an object with a .display_name/.id/.name field.
if ! fields=$(echo "$input" | jq -r '
  (.workspace.current_dir // ""),
  (if .model | type == "object" then .model.display_name // .model.id // .model.name // "claude"
   elif .model | type == "string" then .model
   else "claude"
   end),
  (.context_window.used_percentage // "")
' 2>/dev/null); then
    echo "⚠ invalid input"
    exit 0
fi
{ IFS= read -r cwd; IFS= read -r model; IFS= read -r pct_raw; } <<< "$fields"

# Same result as basename: strip trailing slashes, but keep a lone "/".
dir_name=$cwd
while [ "${dir_name%/}" != "$dir_name" ] && [ -n "${dir_name%/}" ]; do
    dir_name=${dir_name%/}
done
[ "$dir_name" != / ] && dir_name=${dir_name##*/}
[ -z "$model" ] || [ "$model" = "null" ] && model="claude"

# Bedrock ARNs aren't human-readable - map back to a friendly name using the
# same ANTHROPIC_DEFAULT_*_MODEL / *_MODEL_NAME env vars Claude Code itself reads
if [[ "$model" == arn:aws:bedrock:* ]]; then
    for prefix in OPUS SONNET HAIKU; do
        arn_var="ANTHROPIC_DEFAULT_${prefix}_MODEL"
        name_var="ANTHROPIC_DEFAULT_${prefix}_MODEL_NAME"
        if [ "$model" = "${!arn_var}" ] && [ -n "${!name_var}" ]; then
            model="${!name_var}"
            break
        fi
    done
fi

# Clean up model name - remove claude- prefix and date suffix, truncate
if [[ "$model" =~ ^[Cc]laude[\ -]* ]]; then
    model=${model#"${BASH_REMATCH[0]}"}
fi
if [[ "$model" =~ -[0-9]*$ ]]; then
    model=${model%"${BASH_REMATCH[0]}"}
fi
model=${model:0:10}

# Set model background color based on model name
shopt -s nocasematch
if [[ "$model" == *opus* ]]; then
    model_bg=$'\033[45m'      # BG_MAGENTA
    model_fg=$'\033[35m'      # FG_MAGENTA
else
    model_bg=$'\033[44m'      # BG_BLUE
    model_fg=$'\033[34m'      # FG_BLUE
fi
shopt -u nocasematch

# ANSI color codes (using $'...' for proper escape handling)
RESET=$'\033[0m'
BG_BLUE=$'\033[44m'
FG_BLUE=$'\033[34m'
BG_GREEN=$'\033[42m'
FG_GREEN=$'\033[32m'
BG_YELLOW=$'\033[43m'
FG_YELLOW=$'\033[33m'
BG_CYAN=$'\033[46m'
FG_CYAN=$'\033[36m'
BG_RED=$'\033[41m'
FG_RED=$'\033[31m'
BG_ORANGE=$'\033[48;5;208m'
FG_ORANGE=$'\033[38;5;208m'
BG_MAGENTA=$'\033[45m'
FG_MAGENTA=$'\033[35m'
BG_LTGREEN=$'\033[48;5;114m'
FG_LTGREEN=$'\033[38;5;114m'
BG_BLACK=$'\033[40m'
FG_BLACK=$'\033[30m'
FG_WHITE=$'\033[97m'
BOLD=$'\033[1m'
BLINK=$'\033[5m'

# Powerline separator
SEP=''
# Separator space with black background
SPACER="${RESET}${BG_BLACK} ${RESET}"

# Git info. Two cached tiers, so most refreshes start no git process:
#   fast (FAST_TTL): branch, ahead/behind, conflicted, staged, modified
#   slow (SLOW_TTL): untracked count, refreshed in the background
# GIT_OPTIONAL_LOCKS=0 keeps git status from taking index.lock, which would
# make the user's own git commands fail.
export GIT_OPTIONAL_LOCKS=0
FAST_TTL=3
SLOW_TTL=10
cache_dir="${TMPDIR:-/tmp}/claude-statusline"
mkdir -p "$cache_dir" 2>/dev/null
key=$(printf %s "$cwd" | md5)
fast_file="$cache_dir/$key.fast"
slow_file="$cache_dir/$key.slow"
now=$(date +%s)

# Succeeds if the cache file exists and its first field is younger than $2 seconds.
fresh() {
    local ts
    [ -f "$1" ] && read -r ts _ < "$1" && [ $((now - ts)) -lt "$2" ]
}

write_atomic() {
    echo "$2" > "$1.$$" && mv -f "$1.$$" "$1"
}

# On a cache miss, use the computed line directly, so an unwritable cache
# directory does not hide the git segment.
if fresh "$fast_file" "$FAST_TTL"; then
    read -r fast_line < "$fast_file"
else
    if out=$(git -C "$cwd" status --porcelain=v2 --branch -uno 2>/dev/null); then
        oid="" head="" ahead=0 behind=0 conflicted=0 staged=0 modified=0
        while IFS= read -r line; do
            case $line in
                "# branch.oid "*)  oid=${line#\# branch.oid } ;;
                "# branch.head "*) head=${line#\# branch.head } ;;
                "# branch.ab "*)
                    ab=${line#\# branch.ab }
                    ahead=${ab%% *}; ahead=${ahead#+}
                    behind=${ab##*-} ;;
                "u "*) conflicted=$((conflicted + 1)) ;;
                [12]" "*)
                    [[ ${line:2:1} == [MADRC] ]] && staged=$((staged + 1))
                    [[ ${line:3:1} == [MD] ]] && modified=$((modified + 1)) ;;
            esac
        done <<< "$out"
        if [ "$head" = "(detached)" ]; then
            head=$(git -C "$cwd" rev-parse --short HEAD 2>/dev/null) || head=${oid:0:7}
        fi
        fast_line="$now 1 $head $ahead $behind $conflicted $staged $modified"
    else
        fast_line="$now 0"
    fi
    write_atomic "$fast_file" "$fast_line" 2>/dev/null
fi
read -r _ is_repo branch ahead behind conflicted staged modified <<< "$fast_line"

untracked=0
if [ "$is_repo" = 1 ]; then
    [ -f "$slow_file" ] && read -r _ untracked < "$slow_file"
    lock="$slow_file.lock"
    # A scan killed mid-run leaves its lock behind. Clear it after 2 minutes.
    [ -d "$lock" ] && [ -n "$(find "$lock" -maxdepth 0 -mmin +2)" ] && rmdir "$lock"
    if ! fresh "$slow_file" "$SLOW_TTL" && mkdir "$lock" 2>/dev/null; then
        (
            n=$(git -C "$cwd" status --porcelain=v2 2>/dev/null | grep -c '^?')
            write_atomic "$slow_file" "$(date +%s) $n"
            rmdir "$lock"
        ) </dev/null >/dev/null 2>&1 &
    fi
fi

git_segment=""
if [ "$is_repo" = 1 ]; then
    # Build compact git status (starship style)
    git_status=""
    [ "$ahead" -gt 0 ] 2>/dev/null && git_status+="⇡$ahead"
    [ "$behind" -gt 0 ] 2>/dev/null && git_status+="⇣$behind"
    [ "$conflicted" -gt 0 ] && git_status+="=$conflicted"
    [ "$staged" -gt 0 ] && git_status+="+$staged"
    [ "$modified" -gt 0 ] && git_status+="!$modified"
    [ "$untracked" -gt 0 ] && git_status+="?$untracked"

    # Choose color - yellow for dirty branch, light blue for clean branch
    BG_LTBLUE=$'\033[48;5;75m'
    FG_LTBLUE=$'\033[38;5;75m'
    if [ -n "$git_status" ]; then
        git_bg=$BG_YELLOW
        git_fg=$FG_YELLOW
        git_content="  $branch $git_status "
    else
        git_bg=$BG_LTBLUE
        git_fg=$FG_LTBLUE
        git_content="  $branch "
    fi
    git_segment="${FG_BLACK}${git_bg}${SEP}${FG_BLACK}${git_content}"
    next_fg=$git_fg
    next_bg=$BG_CYAN
else
    next_fg=$FG_BLUE
    next_bg=$BG_CYAN
fi

# Context progress bar (uses built-in used_percentage from Claude Code 2.1.6+)
context_segment=""
pct=$(printf "%.0f" "$pct_raw" 2>/dev/null)
if [ -n "$pct" ] && [ "$pct" != "null" ] && [ "$pct" -ge 0 ] 2>/dev/null; then
    # Build progress bar (10 chars wide)
    bar_width=10
    filled=$((pct * bar_width / 100))
    [ "$filled" -gt "$bar_width" ] && filled=$bar_width
    empty=$((bar_width - filled))

    # Colors for filled portion based on level
    if [ "$pct" -gt 95 ]; then
        fill_color=$'\033[38;5;196m'  # bright red
        bar_blink=$BLINK
    elif [ "$pct" -gt 85 ]; then
        fill_color=$'\033[38;5;208m'  # orange
        bar_blink=""
    elif [ "$pct" -gt 70 ]; then
        fill_color=$'\033[38;5;220m'  # yellow
        bar_blink=""
    else
        fill_color=$'\033[38;5;29m'   # forest green
        bar_blink=""
    fi
    empty_color=$'\033[38;5;240m'     # dark gray

    # Build the bar string
    filled_bar=""
    empty_bar=""
    for ((i=0; i<filled; i++)); do filled_bar+="█"; done
    for ((i=0; i<empty; i++)); do empty_bar+="░"; done

    # Segment with dark background
    BG_DARK=$'\033[48;5;236m'
    FG_DARK=$'\033[38;5;236m'
    context_segment="${FG_BLACK}${BG_DARK}${SEP}${bar_blink}${fill_color}${filled_bar}${RESET}${BG_DARK}${empty_color}${empty_bar}${FG_WHITE} ${pct}%${RESET}"
    next_fg=$FG_DARK
fi

# Fallback if no context data
if [ -z "$context_segment" ]; then
    BG_DARK=$'\033[48;5;236m'
    FG_DARK=$'\033[38;5;236m'
    context_segment="${FG_BLACK}${BG_DARK}${SEP}${FG_WHITE} --%${RESET}"
    next_fg=$FG_DARK
fi

# Build output with powerline style
# Model: black on green (clean) or yellow (dirty)
echo -n "${model_bg}${FG_WHITE}${BOLD} $model ${RESET}"
echo -n "${model_fg}${SEP}${SPACER}"
echo -n "${FG_LTGREEN}${BG_LTGREEN}${SEP}${FG_BLACK}  $dir_name ${RESET}"
echo -n "${FG_LTGREEN}${SEP}${SPACER}"
echo -n "$git_segment"
[ -n "$git_segment" ] && echo -n "${git_fg}${SEP}${SPACER}"
echo -n "$context_segment"
echo -n "${next_fg}${SEP}${RESET}"
