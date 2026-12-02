# platforms.mk runs this once per build: build_facts.sh <config dir> <build id> <cpu hz> <D compiler>
# Empty arguments ask git for the id, write no cpu_hz and probe no compiler.
# Prints the ClassInfo probe's answer (true, false, or - when unknown or not asked), then the build id.
dir=$1 id=$2 hz=$3 dc=$4

[ -d "$dir" ] || mkdir -p "$dir"
[ -n "$id" ] || id=$(git describe --always --dirty --abbrev=12 2>/dev/null) || id=unknown

put()
{
    old=
    { IFS= read -r old || :; } 2>/dev/null < "$dir/$1"
    [ "$old" = "$2" ] || printf '%s' "$2" > "$dir/$1"
}
put build_id "$id"
[ -z "$hz" ] || put cpu_hz "$hz"

# The cache names the compiler it probed with its size and mtime, so a replaced compiler probes again.
vtbl=-
if [ -n "$dc" ]; then
    cache=$dir/dc_probe
    bin=$(command -v "$dc") && ident=$(stat -L -c '%s %y' "$bin" 2>/dev/null) || ident=
    head= stamp= cached=
    { read -r head && read -r stamp && read -r cached || :; } 2>/dev/null < "$cache"
    if [ -n "$ident" ] && [ "$head" = "$bin" ] && [ "$stamp" = "$ident" ] && { [ "$cached" = true ] || [ "$cached" = false ]; }; then
        vtbl=$cached
    else
        if out=$(printf 'pragma(msg, "CLASSINFO_VTBL=", __traits(hasMember, TypeInfo_Class, "vtbl"));' | "$dc" -o- - 2>&1); then
            case " $out " in
                *[[:space:]]CLASSINFO_VTBL=true[[:space:]]*) vtbl=true ;;
                *[[:space:]]CLASSINFO_VTBL=false[[:space:]]*) vtbl=false ;;
            esac
        fi
        if [ -n "$ident" ] && [ "$vtbl" != - ]; then
            printf '%s\n%s\n%s\n' "$bin" "$ident" "$vtbl" > "$cache.$$" && mv -f "$cache.$$" "$cache" || rm -f "$cache.$$"
        elif [ -e "$cache" ]; then
            rm -f "$cache"
        fi
    fi
fi

printf '%s %s' "$vtbl" "$id"
