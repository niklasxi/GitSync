#!/usr/bin/env bash
# Personal account synchronizer. Compatible with macOS Bash 3.2.
set -euo pipefail
umask 077
export LC_ALL=C
base=(https://api.github.com https://gitlab.com/api/v4)
uploads=https://uploads.github.com
host=(github.com gitlab.com)
edit=(PATCH PUT)
apply=0 interval=0 state=.sync only=''
usage() { echo 'gitsync.sh [--apply] [--only slug|@profile] [--state dir] [--interval seconds]'; }
die() { echo "ERROR: $*" >&2; exit 2; }
warn() { echo "  ! $*" >&2; touch "$tmp/warnings"; }
while (($#)); do
    case $1 in
        --apply) apply=1 ;;
        --only) only=$(printf %s "${2:?missing slug}" | tr '[:upper:]' '[:lower:]'); shift ;;
        --state) state=${2:?missing directory}; shift ;;
        --interval) interval=${2:?missing seconds}; shift
            [[ $interval =~ ^[1-9][0-9]+$ && $interval -ge 60 ]] || die 'minimum interval 60 seconds' ;;
        --help|-h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
    shift
done
for tool in jq git curl shasum; do command -v "$tool" >/dev/null || die "missing $tool"; done
: "${GITHUB_TOKEN:?set GITHUB_TOKEN}" "${GITLAB_TOKEN:?set GITLAB_TOKEN}"
for value in "$GITHUB_TOKEN" "$GITLAB_TOKEN"; do
    [[ $value != *$'\r'* && $value != *$'\n'* ]] || die 'invalid credential'
done
unset value
mkdir -p "$state"
state=$(cd "$state" && pwd -P)
mkdir "$state/lock" 2>/dev/null || die "another run or stale lock in $state"
tmp=$(mktemp -d "$state/run.XXXXXXXX")
trap 'rm -rf -- "$tmp"; rmdir "$state/lock"' EXIT
trap 'exit 130' INT TERM HUP
printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN" > "$tmp/auth0"
printf 'PRIVATE-TOKEN: %s\n' "$GITLAB_TOKEN" > "$tmp/auth1"
secret=("$GITHUB_TOKEN" "$GITLAB_TOKEN")
unset GITHUB_TOKEN GITLAB_TOKEN GIT_DIR GIT_WORK_TREE GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_ASKPASS="$tmp/askpass"
cat > "$GIT_ASKPASS" <<'ASK'
#!/bin/sh
case "$1" in
    Username*) printf '%s\n' "$SYNC_USER" ;;
    Password*) printf '%s\n' "$SYNC_SECRET" ;;
    *) exit 1 ;;
esac
ASK
chmod 700 "$GIT_ASKPASS"

# Authenticate only the original API request. Redirected storage URLs get no tokens.
api() {
    local i=$1 path=$2 method=${3:-GET} body=${4:-} output=${5:-} url status location response
    local -a opts
    url=${base[i]}$path
    if [[ $path == https://* || $path == http://* ]]; then
        [[ $i == 0 && $path == "$uploads/"* ]] || die 'invalid API URL'
        url=$path
    fi
    opts=(-q -fsS --connect-timeout 20 --max-time 1800 -H "@$tmp/auth$i" -X "$method")
    if [[ $method != GET && $apply != 1 ]]; then die 'dry-run write blocked'; fi
    if [[ $body == @* ]]; then
        opts+=(-H 'Content-Type: application/octet-stream' -T "${body#@}")
    elif [[ -n $body ]]; then
        opts+=(-H 'Content-Type: application/json' --data-binary @-)
    fi
    if [[ -n $output ]]; then
        status=$(curl "${opts[@]}" -H 'Accept: application/octet-stream' -o "$output" -w '%{http_code} %{redirect_url}' "$url")
        case $status in
            2*) ;;
            "3"??" https://"*) location=${status#* }
                curl -q -fsSL --proto '=https' --max-redirs 5 --max-time 1800 -o "$output" "$location" ;;
            *) die 'bad download response' ;;
        esac
    else
        response=$(mktemp "$tmp/reply.XXXXXXXX")
        status=$(printf %s "$body" | curl "${opts[@]}" -o "$response" -w '%{http_code}' "$url") || return 1
        [[ $status == 2?? ]] || die "unexpected API status $status"
        cat "$response"
        rm -f "$response"
    fi
}
pages() {
    local i=$1 path=$2 page=1 sep='?' count
    [[ $path != *'?'* ]] || sep='&'
    while :; do
        api "$i" "$path${sep}per_page=100&page=$page" > "$tmp/page"
        count=$(jq -e 'if type=="array" then length else error("invalid list") end' "$tmp/page")
        jq -c '.[]' "$tmp/page"
        if ((count<100)); then break; fi
        page=$((page+1))
    done
}
# Pair two JSON streams by key. Duplicate names must never silently overwrite an entry.
pair_lists() {
    jq -cn --slurpfile a "$1" --slurpfile b "$2" --arg field "$3" '
      def index_by: group_by(.[$field]) | map(if length!=1 then error("duplicate key")
        else {key:.[0][$field],value:.[0]} end) | from_entries;
      ($a|index_by) as $x | ($b|index_by) as $y |
      (($x+$y)|keys[]) as $k | [$k,$x[$k],$y[$k]]'
}
remote() { printf 'https://%s/%s/%s.git' "${host[$1]}" "${login[$1]}" "${slug[$1]}"; }
git_peer() {
    local i=$1 users=(x-access-token oauth2)
    shift
    SYNC_USER=${users[i]} SYNC_SECRET=${secret[i]} git -c core.hooksPath=/dev/null -C "$cache" "$@"
}
sync_git() {
    local i other k a b dest hash branch prefix spec
    git init --bare -q "$cache"
    for i in 0 1; do
        prefix=refs/peer$i
        git_peer "$i" fetch -q --prune --no-tags --no-write-fetch-head "$(remote "$i")" \
            "+refs/heads/*:$prefix/heads/*" "+refs/tags/*:$prefix/tags/*"
        git -C "$cache" for-each-ref --format='%(refname:strip=2) %(objectname)' "$prefix/" | sort > "$tmp/refs$i"
        : > "$tmp/push$i"
    done
    join -a 1 -a 2 -e - -o '0,1.2,2.2' "$tmp/refs0" "$tmp/refs1" > "$tmp/refs"
    : > "$tmp/tags"
    while read -r k a b; do
        if [[ $k == tags/* ]]; then
            if [[ $a != - && $b != - && $a != "$b" ]]; then warn "tag conflict $k"; continue; fi
            printf '%s\n' "${k#tags/}" >> "$tmp/tags"
        fi
        [[ $a != "$b" ]] || continue
        if [[ $a == - ]]; then dest=0
        elif [[ $b == - ]]; then dest=1
        elif git -C "$cache" merge-base --is-ancestor "$a" "$b"; then dest=0
        elif git -C "$cache" merge-base --is-ancestor "$b" "$a"; then dest=1
        else warn "diverged $k"; continue
        fi
        hash=$a
        [[ $dest == 1 ]] || hash=$b
        echo "  $k -> ${host[dest]}"
        printf '%s:refs/%s\n' "$hash" "$k" >> "$tmp/push$dest"
    done < "$tmp/refs"
    for i in 0 1; do
        [[ $apply == 1 && -s $tmp/push$i ]] || continue
        local -a specs
        specs=()
        while IFS= read -r spec; do specs+=("$spec"); done < "$tmp/push$i"
        git_peer "$i" push --atomic "$(remote "$i")" "${specs[@]}"
        other=$((1-i))
        branch=$(jq -r '.default_branch // empty' <<< "${repo[other]}")
        if [[ -n $branch ]] && ! grep -q '^heads/' "$tmp/refs$i" && grep -Fq "heads/$branch " "$tmp/refs$other"; then
            api "$i" "${root[i]}" "${edit[i]}" "$(jq -cn --arg b "$branch" '{default_branch:$b}')" >/dev/null
        fi
    done
}
# Return the source side. -1 means equal, -2 means manual resolution.
direction() {
    jq -nr --argjson a "$1" --argjson b "$2" --argjson old "$3" '
      if $a==$b then -1 elif $a==null or $a==$old then 1
      elif $b==null or $b==$old then 0 else -2 end'
}
save_record() {
    if [[ $apply == 1 ]]; then
        printf '%s\n' "$record" > "$tmp/record"
        mv "$tmp/record" "$record_path"
    fi
}
download() {
    local i=$1 asset=$2 output=$3 path url prefix
    if [[ $i == 0 ]]; then
        path="${root[0]}/releases/assets/$(jq -er '.id|numbers' <<< "$asset")"
    else
        url=$(jq -er .url <<< "$asset")
        for prefix in "https://gitlab.com/-/project/$glid" "https://gitlab.com/${login[1]}/${slug[1]}"; do
            if [[ $url == "$prefix/uploads/"* ]]; then url="${base[1]}${root[1]}${url#"$prefix"}"; fi
        done
        prefix="${base[1]}${root[1]}"
        path=${url#"$prefix"}
        if [[ $url != "$prefix/"* || $path == *..* ]] ||
           [[ ! $path =~ ^/packages/generic/[a-zA-Z0-9_+./~-]+$ && ! $path =~ ^/uploads/[a-zA-Z0-9]{32}/[a-zA-Z0-9_+.~-]+$ ]]; then
            warn "unsupported GitLab download link: $filename"
            return 0
        fi
        path="${root[1]}$path"
    fi
    api "$i" "$path" GET '' "$output"
}
checksum() { shasum -a 256 "$1" | cut -d' ' -f1; }
sync_assets() {
    local i row filename dest src path body hash new file
    local -a asset
    for i in 0 1; do
        : > "$tmp/assets$i"
        if [[ ${rel[i]} != null ]]; then pages "$i" "${relpath[i]}${suffix[i]}" > "$tmp/assets$i"; fi
    done
    pair_lists "$tmp/assets0" "$tmp/assets1" name > "$tmp/files"
    while IFS= read -r row; do
        filename=$(jq -r '.[0]' <<< "$row")
        if [[ ! $filename =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*$ || $filename == *..* || $filename == *. ]]; then
            warn "unsupported filename $filename"; continue
        fi
        dest=-1
        for i in 0 1; do
            asset[i]=$(jq -c ".[$((i+1))]" <<< "$row")
            rm -f "$tmp/file$i"
            if [[ ${asset[i]} == null ]]; then dest=$i
            else
                download "$i" "${asset[i]}" "$tmp/file$i"
                [[ -f $tmp/file$i ]] || continue 2
            fi
        done
        if [[ $dest != -1 ]]; then
            echo "    $filename -> ${host[dest]}"
            [[ $apply == 1 ]] || continue
            src=$((1-dest))
            file="$tmp/file$src"
            if [[ $dest == 0 ]]; then
                path="$uploads${relpath[0]}/assets?name=$(jq -nr --arg n "$filename" '$n|@uri')"
                new=$(api 0 "$path" POST "@$file")
            else
                hash=$(checksum "$file")
                path="${root[1]}/packages/generic/gitsync/1.0.0/$hash-$filename"
                api 1 "$path" PUT "@$file" >/dev/null
                body=$(jq -cn --arg n "$filename" --arg u "${base[1]}$path" \
                    '{name:$n,url:$u,link_type:"package",direct_asset_path:("/"+$n)}')
                new=$(api 1 "${relpath[1]}/assets/links" POST "$body")
            fi
            [[ $(jq -r .name <<< "$new") == "$filename" ]] || die 'asset renamed'
            download "$dest" "$new" "$tmp/file$dest"
        fi
        if [[ $(checksum "$tmp/file0") != "$(checksum "$tmp/file1")" ]]; then warn "SHA-256 mismatch: $filename"; fi
    done < "$tmp/files"
}
sync_releases() {
    local i row tag src dest body old value encoded
    local -a rel relpath fields
    local suffix=(/assets /assets/links)
    for i in 0 1; do pages "$i" "${root[i]}/releases" > "$tmp/releases$i"; done
    pair_lists "$tmp/releases0" "$tmp/releases1" tag_name > "$tmp/releases"
    while IFS= read -r row; do
        tag=$(jq -er '.[0]' <<< "$row")
        if jq -e '.[1].draft or .[1].prerelease or .[2].upcoming_release' <<< "$row" >/dev/null; then
            warn "skipped unpublished or prerelease $tag"; continue
        fi
        if ! grep -Fxq -- "$tag" "$tmp/tags"; then warn "missing or conflicting release tag $tag"; continue; fi
        encoded=$(jq -nr --arg tag "$tag" '$tag|@uri')
        for i in 0 1; do
            rel[i]=$(jq -c ".[$((i+1))]" <<< "$row")
            fields[i]=$(jq -c 'if .==null then null else
              [(if (.name//"")=="" then .tag_name else .name end),(.body//.description//"")] end' <<< "${rel[i]}")
        done
        relpath[0]="${root[0]}/releases/$(jq -r '.id//empty' <<< "${rel[0]}")"
        relpath[1]="${root[1]}/releases/$encoded"
        old=$(jq -c --arg tag "$tag" '.releases[$tag]' <<< "$record")
        src=$(direction "${fields[0]}" "${fields[1]}" "$old")
        if [[ $src == -2 ]]; then warn "different values for release $tag"; continue; fi
        value=${fields[0]}
        if [[ $src != -1 ]]; then
            dest=$((1-src))
            value=${fields[src]}
            echo "  release $tag -> ${host[dest]}"
            if [[ $apply == 1 ]]; then
                body=$(jq -cn --argjson v "$value" --argjson i "$dest" \
                   '{name:$v[0]} + (if $i==0 then {body:$v[1]} else {description:$v[1]} end)')
                if [[ ${rel[dest]} == null ]]; then
                    body=$(jq -c --arg t "$tag" '.tag_name=$t' <<< "$body")
                    rel[dest]=$(api "$dest" "${root[dest]}/releases" POST "$body")
                    if [[ $dest == 0 ]]; then relpath[0]="${root[0]}/releases/$(jq -er .id <<< "${rel[0]}")"; fi
                else
                    api "$dest" "${relpath[dest]}" "${edit[dest]}" "$body" >/dev/null
                fi
            fi
        fi
        record=$(jq -c --arg t "$tag" --argjson v "$value" '.releases[$t]=$v' <<< "$record")
        save_record
        sync_assets
    done < "$tmp/releases"
}
sync_description() {
    local i src dest value old
    local -a desc
    for i in 0 1; do desc[i]=$(jq -c '.description//""' <<< "${repo[i]}"); done
    old=$(jq -c .description <<< "$record")
    src=$(direction "${desc[0]}" "${desc[1]}" "$old")
    if [[ $src == -2 ]]; then warn 'different values for description'; return 0; fi
    value=${desc[0]}
    if [[ $src != -1 ]]; then
        dest=$((1-src))
        value=${desc[src]}
        echo "  description -> ${host[dest]}"
        if [[ $apply == 1 ]]; then
            api "$dest" "${root[dest]}" "${edit[dest]}" "{\"description\":$value}" >/dev/null
        fi
    fi
    record=$(jq -c --argjson d "$value" '.description=$d' <<< "$record")
    save_record
}
project() {
    local row=$1 key=$2 i other name vis body dest ghid glid cache record_path record prior
    local -a repo slug root
    echo "$key"
    [[ $key =~ ^[a-z0-9_.-]+$ || $key == @profile ]] || die 'invalid project name'
    record_path="$state/pair-$key.json"
    record='{}'
    if [[ -f $record_path ]]; then record=$(jq -ce . "$record_path"); fi
    for i in 0 1; do
        repo[i]=$(jq -c ".[$((i+1))]" <<< "$row")
        prior=$(jq -r --argjson i "$i" '.ids[$i]//empty' <<< "$record")
        if [[ -n $prior && $prior != "$(jq -r .id <<< "${repo[i]}")" ]]; then
            warn 'project missing or replaced'; return 0
        fi
        [[ ${repo[i]} != null ]] || continue
        if jq -e '.archived or .disabled or .marked_for_deletion_on' <<< "${repo[i]}" >/dev/null; then
            warn 'archived, disabled or pending deletion'; return 0
        fi
        slug[i]=$(jq -er '._slug' <<< "${repo[i]}")
        [[ ${slug[i]} =~ ^[a-zA-Z0-9_.-]+$ ]] || die 'invalid slug'
        if jq -e --arg k "$key" --argjson i "$i" --argjson id "$(jq -er .id <<< "${repo[i]}")" \
          'any(.[]; .ids[$i]==$id and .key!=$k)' "$tmp/known" >/dev/null; then
            warn 'rename detected'; return 0
        fi
    done
    for i in 0 1; do
        [[ ${repo[i]} == null ]] || continue
        other=$((1-i))
        name=${slug[other]}
        if [[ $key == @profile ]]; then name=${login[i]}
        elif [[ $key == "$(printf %s "${login[i]}" | tr '[:upper:]' '[:lower:]')" ]]; then
            warn 'reserved profile name'; return 0
        fi
        vis=$(jq -r .visibility <<< "${repo[other]}")
        if [[ $vis != public && $vis != private ]]; then warn 'unsupported visibility'; return 0; fi
        echo "  create $vis ${host[i]}/$name including Git history and published releases"
        [[ $apply == 1 ]] || return 0
        body=$(jq -c --arg name "$name" --argjson i "$i" '
          {name:$name,description:(.description//"")} +
          (if $i==0 then {private:(.visibility=="private"),auto_init:false}
           else {path:$name,visibility,initialize_with_readme:false} end)' <<< "${repo[other]}")
        local create=(/user/repos /projects)
        repo[i]=$(api "$i" "${create[i]}" POST "$body")
        slug[i]=$name
    done
    vis=$(jq -r .visibility <<< "${repo[0]}")
    if [[ ( $vis != public && $vis != private ) || $vis != "$(jq -r .visibility <<< "${repo[1]}")" ]]; then
        warn 'visibility mismatch'; return 0
    fi
    ghid=$(jq -er '.id|numbers' <<< "${repo[0]}")
    glid=$(jq -er '.id|numbers' <<< "${repo[1]}")
    root=("/repos/${login[0]}/${slug[0]}" "/projects/$glid")
    cache="$state/$ghid-$glid.git"
    record=$(jq -c --arg key "$key" --argjson ids "[$ghid,$glid]" '.key=$key | .ids=$ids' <<< "$record")
    save_record
    sync_git
    sync_description
    sync_releases
}
scan() {
    local i path row key accounts found=0
    local -a login uid
    rm -f "$tmp/warnings"
    for i in 0 1; do
        api "$i" /user > "$tmp/user"
        login[i]=$(jq -er '.login//.username' "$tmp/user")
        uid[i]=$(jq -er '.id|numbers' "$tmp/user")
        [[ ${login[i]} =~ ^[a-zA-Z0-9_.-]+$ ]] || die 'invalid login'
    done
    accounts="${uid[0]}-${uid[1]}"
    if [[ -f $state/accounts && $(cat "$state/accounts") != "$accounts" ]]; then die 'state belongs to other accounts'; fi
    if [[ $apply == 1 ]]; then echo "$accounts" > "$state/accounts"; echo APPLY; else echo 'DRY RUN'; fi
    echo "${login[0]} <-> ${login[1]}"
    for i in 0 1; do
        path='/user/repos?affiliation=owner'
        if [[ $i == 1 ]]; then path="/users/${uid[i]}/projects"; fi
        pages "$i" "$path" | jq -c --arg login "${login[i]}" --argjson id "${uid[i]}" --argjson i "$i" '
          if $i==0 then select(.owner.id==$id) | ._slug=.name
          else select((.namespace.full_path|ascii_downcase)==($login|ascii_downcase)) | ._slug=.path end |
          .key=(._slug|ascii_downcase) | if .key==($login|ascii_downcase) then .key="@profile" else . end' > "$tmp/list$i"
    done
    if compgen -G "$state/pair-*.json" >/dev/null; then
        jq -s . "$state"/pair-*.json > "$tmp/known"
    else echo '[]' > "$tmp/known"; fi
    pair_lists "$tmp/list0" "$tmp/list1" key > "$tmp/projects"
    while IFS= read -r row; do
        key=$(jq -er '.[0]' <<< "$row")
        [[ -z $only || $only == "$key" ]] || continue
        found=1
        # Run separately so a failed API call cannot continue with incomplete input.
        ( set -e; project "$row" "$key" ) </dev/null &
        if ! wait "$!"; then warn "failed project $key"; fi
    done < "$tmp/projects"
    if [[ -n $only && $found == 0 ]]; then warn "unknown project $only"; fi
}
while :; do
    if [[ $interval == 0 ]]; then
        scan
        if [[ -e $tmp/warnings ]]; then exit 1; fi
        exit 0
    fi
    ( set -e; scan ) &
    if ! wait "$!"; then echo "Scan failed. Retrying in $interval seconds." >&2; fi
    sleep "$interval"
done
