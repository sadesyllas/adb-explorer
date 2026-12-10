#!/bin/zsh
set -eu
setopt PIPE_FAIL

usage() {
    cat <<'EOF'
Usage: ./install.zsh [--no-launch] [--applications-dir DIRECTORY]
       ./install.zsh --cleanup [--applications-dir DIRECTORY]

Build, install and open ADB Explorer in ~/Applications. Set
ADB_EXPLORER_TEAM_ID if several Apple Development teams are available.
--no-launch installs the signed bundle without opening it.
--cleanup asks the installed app to remove its Finder location and login item, then quit.
EOF
}

fail() {
    print -u2 -r -- "$*"
    exit 1
}

bundle_id=org.adbexplorer.ADBExplorer
applications_dir="$HOME/Applications"
launch=1
cleanup_only=0
while (( $# )); do
    case $1 in
        --no-launch) launch=0 ;;
        --cleanup) cleanup_only=1 ;;
        --applications-dir)
            (( $# >= 2 )) || fail "--applications-dir needs a directory."
            applications_dir=${2:a}
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; fail "Unknown option: $1" ;;
    esac
    shift
done
app="$applications_dir/ADB Explorer.app"
legacy="$applications_dir/Android Devices.app"
lock="$applications_dir/.adb-explorer-install"

owns_bundle() {
    [[ -d $1 && ! -L $1 ]] &&
        /usr/bin/codesign --verify --strict "-R=anchor apple generic and identifier \"$bundle_id\"" "$1" 2>/dev/null
}

signing_team() {
    /usr/bin/codesign -dv "$1" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p'
}

report_install_lock() {
    local owner='' previous installed
    [[ -d $lock && ! -L $lock ]] || fail "An unexpected item occupies the staging path $lock. Inspect it before retrying."
    if [[ -f "$lock/owner" && ! -L "$lock/owner" ]]; then
        read -r owner < "$lock/owner" || true
        if [[ $owner == <1-> ]] && /bin/kill -0 "$owner" 2>/dev/null; then
            fail "Installation staging is owned by process $owner. Use Activity Monitor or ps -p $owner to confirm whether the installer is still running. Wait for it to finish before changing $lock."
        fi
    fi
    print -u2 -r -- "Staging from an earlier install remains at $lock."
    print -u2 -r -- "After confirming the earlier installer has stopped, use Finder’s Go to Folder to locate the staging folder and move the entire folder to a separate location for safekeeping."
    for installed in "$app" "$legacy"; do
        previous="$lock/previous/${installed:t}"
        if owns_bundle "$previous"; then
            print -u2 -r -- "The saved signed app is in previous/${installed:t} inside that folder. If $installed is free, copy it back there under the same name."
        fi
    done
    fail "Run the installer again after moving the staging folder aside."
}

if (( cleanup_only )); then
    (( launch )) || fail "Use --no-launch to install and --cleanup separately to unregister."
    if [[ ! -e $app && ! -L $app ]]; then
        fail "ADB Explorer is missing from $applications_dir. If it is in the Bin, use Put Back. Otherwise run ./install.zsh --no-launch with the original signing team, then retry cleanup. If you have Android Devices.app, quit it before that update."
    fi
    owns_bundle "$app" || fail "Cannot verify the signed ADB Explorer bundle at $app."
    if cleanup_arg=$(/usr/bin/plutil -extract ADBExplorerCleanupArgument raw "$app/Contents/Info.plist" 2>/dev/null); then
        # NSRunningApplication requests a normal Quit from this exact installed copy.
        running=$(/usr/bin/osascript -l JavaScript - "$app" "$bundle_id" <<'JXA'
ObjC.import('AppKit')
function run([path, bundleID]) {
    const url = $.NSURL.fileURLWithPathIsDirectory(path, true).URLByResolvingSymlinksInPath
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(bundleID)
    for (let i = 0; i < apps.count; i++) {
        const app = apps.objectAtIndex(i)
        if (app.bundleURL.URLByResolvingSymlinksInPath.isEqual(url)) {
            if (!app.terminate) throw Error("The running app declined the quit request.")
            return "yes"
        }
    }
    return "no"
}
JXA
        ) || fail "Could not request cleanup for $app."
        if [[ $running == no ]]; then
            /usr/bin/open -a "$app" --args "$cleanup_arg" || fail "Could not start cleanup for $app."
        fi
    else
        # Older installations accept cleanup through their confirmation dialog.
        scheme=$(/usr/bin/plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$app/Contents/Info.plist" 2>/dev/null) || scheme=''
        [[ $scheme == "$bundle_id" ]] || fail "This bundle predates terminal cleanup. Quit it and update with ./install.zsh --no-launch first."
        /usr/bin/open -a "$app" -u "$bundle_id://unregister-and-quit" --args --unregister-and-quit ||
            fail "Could not request cleanup for $app."
    fi
    print -r -- "Cleanup requested. Move ADB Explorer to the Bin after it quits."
    exit 0
fi

[[ $(/usr/bin/uname -s) == Darwin ]] || fail "Run this installer on macOS."
[[ ! -e $lock && ! -L $lock ]] || report_install_lock
/usr/bin/xcodebuild -version >/dev/null 2>&1 ||
    fail "Open full Xcode once to finish setup, then select it under Xcode → Settings → Locations → Command Line Tools."

existing=''
if [[ -e $app || -L $app ]]; then
    owns_bundle "$app" || fail "An unrelated or damaged bundle occupies $app. Move it aside before installing."
    existing=$app
fi
if owns_bundle "$legacy"; then
    [[ -z $existing ]] || fail "Both the current and previous ADB Explorer bundles exist in $applications_dir. Move the extra copy aside before updating."
    existing=$legacy
fi

available_teams() {
    local valid_hashes pem='' line metadata hash team
    valid_hashes=$(/usr/bin/security find-identity -v -p codesigning |
        /usr/bin/awk '/"Apple Development:/ { print toupper($2) }') || return 1
    [[ -n $valid_hashes ]] || return 0
    # The certificate common name can contain a personal identifier. Match
    # valid identities by fingerprint and use the certificate's team field.
    while IFS= read -r line; do
        pem+="$line"$'\n'
        [[ $line == '-----END CERTIFICATE-----' ]] || continue
        metadata=$(print -nr -- "$pem" | /usr/bin/openssl x509 -noout -sha1 -fingerprint -subject -nameopt RFC2253)
        pem=''
        hash=$(print -r -- "$metadata" | /usr/bin/sed -n 's/^.* Fingerprint=//p' | /usr/bin/tr -d ':')
        team=$(print -r -- "$metadata" | /usr/bin/sed -nE 's/^subject=.*[, ]OU=([A-Z0-9]{10})(,.*)?$/\1/p')
        if [[ -n $team && $'\n'$valid_hashes$'\n' == *$'\n'${(U)hash}$'\n'* ]]; then
            print -r -- "$team"
        fi
    done < <(/usr/bin/security find-certificate -a -p -c 'Apple Development' 2>/dev/null)
    return 0
}

team=${ADB_EXPLORER_TEAM_ID:-}
if [[ -n $existing ]]; then
    previous_team=$(signing_team "$existing")
    [[ -z $team || $team == "$previous_team" ]] ||
        fail "The installed app uses a different signing team. Use its original team to keep access to the existing Finder state."
    team=$previous_team
fi
teams=$(available_teams | /usr/bin/sort -u)
[[ -n $teams ]] ||
    fail "Create an Apple Development signing identity in Xcode → Settings → Accounts → Manage Certificates, then run this script again."
if [[ -z $team ]]; then
    [[ $teams != *$'\n'* ]] ||
        fail "Several Apple Development teams are available. Choose your team in Xcode and run ADB_EXPLORER_TEAM_ID=YOUR_TEAM_ID ./install.zsh. Available team IDs: ${(j:, :)${(f)teams}}"
    team=$teams
fi
[[ $'\n'$teams$'\n' == *$'\n'$team$'\n'* ]] ||
    fail "There is no valid Apple Development signing identity for team $team. Check Xcode → Settings → Accounts → Manage Certificates."

require_quit() {
    if [[ -n $(/usr/bin/lsappinfo find "bundleID=$bundle_id") ]]; then
        fail "Finish active transfers and choose Quit in the ADB Explorer menu before updating."
    fi
}

require_quit
/bin/mkdir -p "$applications_dir"
if ! /bin/mkdir "$lock"; then
    [[ ! -e $lock && ! -L $lock ]] || report_install_lock
    fail "Could not create $lock. Check write access to $applications_dir."
fi
scratch=''
backup=''
published=0
finish() {
    if (( ! published )) && [[ -n $backup && -e $backup ]]; then
        /bin/mv -n "$backup" "$applications_dir/" || true
        if [[ -e $backup ]]; then
            print -u2 -r -- "The previous app is safe at $backup. Move it back when the install path is clear."
            return
        fi
    fi
    if [[ -n $scratch ]]; then /bin/rm -rf -- "$scratch"; fi
    /bin/rm -rf -- "$lock"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
print -r -- "$$" > "$lock/owner"
scratch=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/adb-explorer-build.XXXXXX")
project="${0:A:h}/ADBExplorer.xcodeproj"
print -r -- "Building and signing ADB Explorer…"
/usr/bin/xcodebuild -quiet -project "$project" -scheme ADBExplorer -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$scratch/derived" \
    DEVELOPMENT_TEAM="$team" CODE_SIGN_IDENTITY='Apple Development' build ||
    fail "The signed build failed. Review Xcode's error above and check the signing identity and selected Xcode."

staged="$lock/${app:t}"
/usr/bin/ditto "$scratch/derived/Build/Products/Debug/${app:t}" "$staged"
provider="$staged/Contents/PlugIns/ADBExplorerFileProvider.appex"
owns_bundle "$staged" && [[ $(signing_team "$staged") == "$team" ]] &&
    /usr/bin/codesign --verify --strict --deep "$staged" &&
    /usr/bin/codesign --verify --strict "-R=anchor apple generic and identifier \"$bundle_id.FileProvider\"" "$provider" &&
    [[ $(signing_team "$provider") == "$team" ]] ||
    fail "The staged app and File Provider did not pass signature verification."

require_quit
if [[ -n $existing ]]; then
    owns_bundle "$existing" && [[ $(signing_team "$existing") == "$team" ]] ||
        fail "The bundle at $existing changed during the build. Inspect it before retrying."
    /bin/mkdir "$lock/previous"
    backup="$lock/previous/${existing:t}"
    /bin/mv "$existing" "$backup"
fi
/bin/mv -n "$staged" "$applications_dir/"
[[ ! -e $staged ]] || fail "The install path was occupied during the build. No existing bundle was replaced."
published=1
print -r -- "Installed $app"
if (( launch )); then
    /usr/bin/open "$app" || fail "The app was installed. Open $app in Finder to start it."
fi
