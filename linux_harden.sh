#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$(date +%Y%m%d_%H%M%S)"
WORK="/root/cp_work"
BACKUP="$WORK/backup_$STAMP"
REPORT="$WORK/report_$STAMP.txt"
LOG="$WORK/log_$STAMP.txt"

SELF_USER=""
ADMINS=""
USERS=""
NEW_USERS=""
NEW_GROUPS=""
CRITICAL=""
ALLOW_PORTS=""
AUTHORIZED_PKGS=""
TEMP_PASS=""
AUTO=0
DISTRO=""
CODENAME=""
UBU_CODENAME=""

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'

log() { echo "${GRN}[+]${RST} $*"; echo "[+] $*" >> "$LOG"; }
warn() { echo "${YLW}[!]${RST} $*"; echo "[!] $*" >> "$LOG"; }
err() { echo "${RED}[x]${RST} $*"; echo "[x] $*" >> "$LOG"; }
hdr() { echo; echo "${BLU}==== $* ====${RST}"; echo "==== $* ====" >> "$LOG"; }
rep() { echo "$*" >> "$REPORT"; }
rephdr() { { echo; echo "######## $* ########"; } >> "$REPORT"; }

ask() {
    local prompt="$1" def="${2:-n}" ans
    if [ "$AUTO" = "1" ]; then [ "$def" = "y" ]; return; fi
    local tty=/dev/stdin
    [ -r /dev/tty ] && [ ! -t 0 ] && tty=/dev/tty
    if [ "$def" = "y" ]; then read -r -p "$prompt [Y/n] " ans < "$tty"; ans="${ans:-y}"; else read -r -p "$prompt [y/N] " ans < "$tty"; ans="${ans:-n}"; fi
    [[ "$ans" =~ ^[Yy] ]]
}

in_list() { local needle="$1"; shift; local x list="$*"; for x in $list; do [ "$x" = "$needle" ] && return 0; done; return 1; }
is_critical() { in_list "$1" "$CRITICAL"; }
pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }
svc_exists() { systemctl list-unit-files "$1.service" 2>/dev/null | grep -q "^$1.service"; }

bk() {
    local f
    for f in "$@"; do
        [ -e "$f" ] || continue
        mkdir -p "$BACKUP$(dirname "$f")"
        cp -a "$f" "$BACKUP$f" 2>/dev/null
    done
}

set_space_kv() {
    local file="$1" key="$2" val="$3"
    [ -f "$file" ] || touch "$file"
    python3 - "$file" "$key" "$val" <<'PY2'
import sys,re
path,key,val=sys.argv[1:4]
lines=open(path).read().splitlines()
pat=re.compile(r'^\s*#?\s*'+re.escape(key)+r'(\s|$)',re.I)
live=re.compile(r'^\s*'+re.escape(key)+r'(\s|$)',re.I)
out=[];done=False
idx=[i for i,l in enumerate(lines) if live.match(l)]
if not idx: idx=[i for i,l in enumerate(lines) if pat.match(l)]
first=idx[0] if idx else None
for i,l in enumerate(lines):
    if i==first:
        out.append(f"{key} {val}");done=True;continue
    if live.match(l) and done:
        continue
    out.append(l)
if not done:
    m=[i for i,l in enumerate(out) if re.match(r'^\s*Match\s',l)]
    if m: out.insert(m[0],f"{key} {val}")
    else: out.append(f"{key} {val}")
open(path,'w').write("\n".join(out)+"\n")
PY2
}

set_eq_kv() {
    local file="$1" key="$2" val="$3" sep="${4:-=}"
    [ -f "$file" ] || touch "$file"
    local ek
    ek="$(printf '%s' "$key" | sed 's/[.[\*^$/]/\\&/g')"
    if grep -qE "^[[:space:]]*[#;]?[[:space:]]*${ek}[[:space:]]*=" "$file"; then
        sed -i -E "s/^[[:space:]]*[#;]?[[:space:]]*${ek}[[:space:]]*=.*/${key}${sep}${val}/" "$file"
    else
        echo "${key}${sep}${val}" >> "$file"
    fi
}

set_ini() {
    local file="$1" section="$2" key="$3" val="$4"
    [ -f "$file" ] || touch "$file"
    python3 - "$file" "$section" "$key" "$val" <<'PY'
import sys,re
path,section,key,val=sys.argv[1:5]
lines=open(path).read().splitlines()
out=[];insec=False;done=False;found=False
for l in lines:
    m=re.match(r'^\s*\[(.+)\]\s*$',l)
    if m:
        if insec and not done:
            out.append(f"{key}={val}");done=True
        insec=(m.group(1)==section);found=found or insec
        out.append(l);continue
    if insec and re.match(r'^\s*#?\s*'+re.escape(key)+r'\s*=',l):
        if not done:
            out.append(f"{key}={val}");done=True
        continue
    out.append(l)
if insec and not done:
    out.append(f"{key}={val}");done=True
if not found:
    out.append("");out.append(f"[{section}]");out.append(f"{key}={val}")
open(path,'w').write("\n".join(out)+"\n")
PY
}

human_users() { awk -F: '$3>=1000 && $3<65534 {print $1}' /etc/passwd; }

need_root() {
    if [ "$(id -u)" -ne 0 ]; then echo "Run as root: sudo bash $0   (Debian with no sudo: su - , then bash $0)"; exit 1; fi
}

detect_distro() {
    . /etc/os-release
    DISTRO="${ID:-unknown}"
    CODENAME="${VERSION_CODENAME:-}"
    UBU_CODENAME="${UBUNTU_CODENAME:-}"
    log "Detected $PRETTY_NAME (id=$DISTRO codename=$CODENAME)"
}

load_config() {
    local c
    for c in "$SCRIPT_DIR/cp.conf" /root/cp.conf; do
        if [ -f "$c" ]; then
            . "$c"; log "Loaded settings from $c"; return; fi
    done
    warn "No cp.conf found. Answer from the README."
    read -r -p "Your own login (auto-login account, never touched): " SELF_USER
    read -r -p "Authorized ADMINS from README (space separated, include yourself): " ADMINS
    read -r -p "Authorized standard USERS from README (space separated): " USERS
    read -r -p "Users the README says to CREATE (user or user:admin, space separated, blank if none): " NEW_USERS
    read -r -p "Groups to create with members (group:user1,user2 space separated, blank if none): " NEW_GROUPS
    echo "Critical service keywords: ssh ftp apache nginx mysql postgresql php samba nfs postfix dovecot bind9 squid cups vnc xrdp x2go docker"
    read -r -p "Critical services from README (space separated): " CRITICAL
    read -r -p "Extra ports to allow in UFW (e.g. 8080/tcp, blank if none): " ALLOW_PORTS
    read -r -p "Packages the README authorizes that look like hacking tools or games (blank if none): " AUTHORIZED_PKGS
    read -r -s -p "Temporary strong password to give other users (blank to skip password changes): " TEMP_PASS; echo
}

save_config() {
    cat > /root/cp.conf <<EOF
SELF_USER="$SELF_USER"
ADMINS="$ADMINS"
USERS="$USERS"
NEW_USERS="$NEW_USERS"
NEW_GROUPS="$NEW_GROUPS"
CRITICAL="$CRITICAL"
ALLOW_PORTS="$ALLOW_PORTS"
AUTHORIZED_PKGS="$AUTHORIZED_PKGS"
TEMP_PASS="$TEMP_PASS"
EOF
    chmod 600 /root/cp.conf
}

m_recon() {
    hdr "Recon report (read only, safe before forensics)"
    rephdr "SYSTEM"; uname -a >> "$REPORT"; cat /etc/os-release >> "$REPORT"
    rephdr "HUMAN USERS (UID>=1000)"; human_users >> "$REPORT"
    rephdr "UID 0 ACCOUNTS"; awk -F: '$3==0{print $1}' /etc/passwd >> "$REPORT"
    rephdr "HIDDEN USERS (UID<1000 WITH LOGIN SHELL)"; awk -F: '$3<1000 && $3!=0 && $7!~/(nologin|false|sync|shutdown|halt)$/{print $1,$3,$7}' /etc/passwd >> "$REPORT"
    rephdr "DUPLICATE UIDS"; cut -d: -f3 /etc/passwd | sort | uniq -d >> "$REPORT"
    rephdr "EMPTY PASSWORDS"; awk -F: '$2==""{print $1}' /etc/shadow >> "$REPORT"
    rephdr "GROUPS: sudo adm root shadow lpadmin docker lxd wheel"
    for g in sudo adm root shadow lpadmin docker lxd wheel admin; do getent group "$g" >> "$REPORT"; done
    rephdr "SUDOERS"; grep -rvhE '^\s*(#|$)' /etc/sudoers /etc/sudoers.d/ 2>/dev/null >> "$REPORT"
    rephdr "LISTENING PORTS"; ss -tulpn >> "$REPORT" 2>&1
    rephdr "RUNNING SERVICES"; systemctl list-units --type=service --state=running --no-pager >> "$REPORT" 2>&1
    rephdr "ENABLED UNITS"; systemctl list-unit-files --state=enabled --no-pager >> "$REPORT" 2>&1
    rephdr "TIMERS"; systemctl list-timers --all --no-pager >> "$REPORT" 2>&1
    rephdr "CRON"; cat /etc/crontab >> "$REPORT" 2>/dev/null; ls -la /etc/cron.* >> "$REPORT" 2>/dev/null
    for u in $(cut -d: -f1 /etc/passwd); do c="$(crontab -l -u "$u" 2>/dev/null)"; [ -n "$c" ] && { rep "--- crontab $u"; rep "$c"; }; done
    rephdr "AT JOBS"; atq >> "$REPORT" 2>/dev/null
    rephdr "RC.LOCAL / LD PRELOAD"; cat /etc/rc.local >> "$REPORT" 2>/dev/null; cat /etc/ld.so.preload >> "$REPORT" 2>/dev/null
    rephdr "PROCESS TREE"; ps -ef --forest >> "$REPORT"
    rephdr "SUID FILES"; find / -xdev -perm -4000 -type f 2>/dev/null >> "$REPORT"
    rephdr "SGID FILES"; find / -xdev -perm -2000 -type f 2>/dev/null >> "$REPORT"
    rephdr "CAPABILITIES"; getcap -r / 2>/dev/null >> "$REPORT"
    rephdr "WORLD WRITABLE FILES (outside /proc /sys /tmp)"; find / -xdev -type f -perm -0002 ! -path '/proc/*' ! -path '/sys/*' ! -path '/tmp/*' ! -path '/var/tmp/*' 2>/dev/null >> "$REPORT"
    rephdr "UNOWNED FILES"; find / -xdev \( -nouser -o -nogroup \) 2>/dev/null >> "$REPORT"
    rephdr "IMMUTABLE ACCOUNT FILES"; lsattr /etc/passwd /etc/shadow /etc/group /etc/gshadow /etc/sudoers 2>/dev/null >> "$REPORT"
    rephdr "AUTHORIZED KEYS"; for d in /root /home/*; do [ -f "$d/.ssh/authorized_keys" ] && { rep "--- $d"; cat "$d/.ssh/authorized_keys" >> "$REPORT"; }; done
    rephdr "HOSTS"; cat /etc/hosts >> "$REPORT"
    rephdr "APT SOURCES"; grep -rhvE '^\s*(#|$)' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null >> "$REPORT"
    rephdr "UFW"; ufw status verbose >> "$REPORT" 2>&1
    rephdr "MEDIA AND ARCHIVES"; media_find >> "$REPORT"
    rephdr "SUSPECT SCRIPTS (sockets, eval, renamed processes)"
    grep -rlIE 'IO::Socket|socket\.socket|fsockopen|/bin/(ba)?sh -i|\$0 *=|nc -e|ncat -e|bash -c .*/dev/tcp' /usr/local /opt /etc /var/www /srv /home /root /usr/share/games /usr/games /tmp /var/tmp /dev/shm 2>/dev/null >> "$REPORT"
    rephdr "WEB SHELL CANDIDATES"
    [ -d /var/www ] && grep -rnlE '(eval|assert|system|exec|shell_exec|passthru|popen|proc_open|fsockopen|base64_decode)\s*\(' /var/www --include='*.php' 2>/dev/null >> "$REPORT"
    rephdr "PROHIBITED PACKAGES INSTALLED"; for p in $(bad_pkgs); do pkg_installed "$p" && rep "$p"; done
    rephdr "SNAPS / FLATPAKS"; snap list >> "$REPORT" 2>/dev/null; flatpak list >> "$REPORT" 2>/dev/null
    rephdr "PAM NULLOK / PERMIT"; grep -rn 'nullok\|pam_permit\|pam_exec' /etc/pam.d/ >> "$REPORT" 2>/dev/null
    rephdr "SYSCTL LIVE"; sysctl -a 2>/dev/null | grep -E 'randomize_va_space|syncookies|ip_forward|sysrq|redirects|source_route|rp_filter|ptrace|dmesg_restrict|kptr' >> "$REPORT"
    log "Report written to $REPORT. Answer forensics questions before cleanup."
}

media_find() {
    find / -xdev -type f \( -iname '*.mp3' -o -iname '*.ogg' -o -iname '*.oga' -o -iname '*.wav' -o -iname '*.flac' -o -iname '*.m4a' -o -iname '*.aac' -o -iname '*.wma' -o -iname '*.mp4' -o -iname '*.m4v' -o -iname '*.avi' -o -iname '*.mkv' -o -iname '*.mov' -o -iname '*.wmv' -o -iname '*.flv' -o -iname '*.webm' -o -iname '*.mpg' -o -iname '*.mpeg' -o -iname '*.gif' -o -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.zip' -o -iname '*.tar' -o -iname '*.tar.gz' -o -iname '*.tgz' -o -iname '*.7z' -o -iname '*.rar' -o -iname '*.deb' -o -iname '*.pcap' -o -iname '*.pcapng' \) \
        ! -path '/proc/*' ! -path '/sys/*' ! -path '/usr/lib/*' ! -path '/usr/lib32/*' ! -path '/usr/lib64/*' ! -path '/usr/libexec/*' ! -path '/usr/share/icons/*' ! -path '/usr/share/pixmaps/*' ! -path '/usr/share/themes/*' ! -path '/usr/share/backgrounds/*' ! -path '/usr/share/doc/*' ! -path '/usr/share/help/*' ! -path '/usr/share/sounds/*' ! -path '/usr/share/locale/*' ! -path '/usr/share/plymouth/*' ! -path '/usr/share/fonts/*' ! -path '/usr/share/mint*' ! -path '/usr/share/cinnamon*' ! -path '/usr/share/gnome*' ! -path '/usr/share/wallpapers/*' ! -path '/usr/share/desktop-base/*' ! -path '/usr/share/images/*' ! -path '/usr/share/app-install/*' ! -path '/usr/share/javascript/*' ! -path '/usr/share/gtk-doc/*' ! -path '/usr/share/firefox*' ! -path '/usr/share/thunderbird*' ! -path '/usr/share/libreoffice/*' ! -path '/usr/share/info/*' ! -path '/usr/share/man/*' ! -path '/usr/src/*' ! -path '/var/lib/*' ! -path '/var/cache/*' ! -path '/snap/*' ! -path '/opt/CyberPatriot/*' ! -path '/boot/*' ! -path '*/.cache/*' ! -path '*/.mozilla/*' ! -path '*/.thunderbird/*' ! -path '*/.local/share/icons/*' ! -path '/etc/alternatives/*' ! -path '/root/cp_work/*' 2>/dev/null
}

bad_pkgs() {
    echo "john john-data hydra hydra-gtk nmap zenmap ncat ndiff ophcrack ophcrack-cli wireshark wireshark-qt wireshark-gtk wireshark-common tshark termshark aircrack-ng nikto sqlmap metasploit-framework netcat-traditional ettercap-common ettercap-graphical ettercap-text-only kismet medusa hashcat fcrackzip doona xprobe yersinia dsniff burpsuite crack crack-common nessus openvas gvm bettercap responder ncrack patator pdfcrack rarcrack sipcrack thc-ipv6 masscan zmap unicornscan arp-scan netdiscover p0f macchanger reaver pixiewps wifite mdk3 mdk4 cowpatty asleep chntpw samdump2 bkhive lcrack sucrack nbtscan enum4linux smbmap crackmapexec impacket-scripts proxychains proxychains4 tor torbrowser-launcher i2p hping3 socat nc.traditional dnsrecon dnsenum fierce whatweb wpscan dirb dirbuster gobuster ffuf wfuzz skipfish w3af beef-xss set sslstrip mitmproxy driftnet tcpflow ngrep steghide stegseek outguess exiftool-tools weevely webshells packit lynis-unused rkhunter-unused freeciv freeciv-client-gtk3 freeciv-server aisleriot gnome-mines gnome-sudoku gnome-mahjongg gnome-chess gnome-robots gnome-tetravex gnome-nibbles gnome-klotski gnome-taquin gnome-2048 quadrapassel five-or-more four-in-a-row hitori iagno lightsoff swell-foop tali minetest minetest-server supertux supertuxkart extremetuxracer frozen-bubble pingus wesnoth openarena nexuiz xonotic 0ad hedgewars warzone2100 sauerbraten alien-arena kpat kmines ksudoku pacman4console nsnake bsdgames moon-buggy ninvaders greed sl cmatrix fortune-mod cowsay transmission transmission-gtk transmission-cli transmission-daemon transmission-qt transmission-common deluge deluged deluge-gtk qbittorrent qbittorrent-nox ktorrent frostwire vuze rtorrent aria2 amule amule-daemon nicotine soulseekqt kodi plexmediaserver jellyfin emby-server minidlna icecast2 darkice vlc-plugin-bittorrent telnet telnetd inetutils-telnet inetutils-telnetd rsh-client rsh-server rsh-redone-client rsh-redone-server rlogin talk talkd ntalk finger fingerd tftp tftp-hpa tftpd tftpd-hpa atftpd ftp pure-ftpd proftpd-basic proftpd-core x11vnc tightvncserver tigervnc-standalone-server vino vnc4server remmina-plugin-vnc anydesk teamviewer rdesktop nis yp-tools ypbind ypserv snmp snmpd xinetd openbsd-inetd inetutils-inetd rpcbind logkeys lkl uberkey pykeylogger ircd-hybrid ircd-irc2 ngircd inspircd unrealircd bitchx irssi-unused wapiti zaproxy armitage maltego recon-ng theharvester spiderfoot bully routersploit commix polenum cewl crunch hashid wordlists seclists dnschef cryptcat sbd pwnat httptunnel iodine dns2tcp ptunnel ptunnel-ng nethack-console crawl angband freedoom prboom-plus chromium-bsu neverball neverputt xmoto armagetronad openttd lincity-ng pioneers gnome-games kdegames pysolfc dosbox scummvm steam steam-installer lutris playonlinux minetest-data luanti luanti-server netsniff-ng rainbowcrack cupp wifiphisher slowhttptest goldeneye sslscan sslyze"
}

m_users() {
    hdr "Users and groups (README driven)"
    local all u
    all="$ADMINS $USERS"
    for u in $(human_users); do
        [ "$u" = "$SELF_USER" ] && continue
        if ! in_list "$u" "$all"; then
            warn "User $u is not in the README lists"
            if ask "Delete unauthorized user $u (home kept in $BACKUP)?" y; then
                pkill -KILL -u "$u" 2>/dev/null
                [ -d "/home/$u" ] && { mkdir -p "$BACKUP/home"; cp -a "/home/$u" "$BACKUP/home/" 2>/dev/null; }
                userdel -r "$u" 2>/dev/null || deluser --remove-home "$u" 2>/dev/null
                log "Deleted $u"
            fi
        fi
    done
    for u in $(awk -F: '$3<1000 && $3!=0 && $7!~/(nologin|false|sync|shutdown|halt)$/{print $1}' /etc/passwd); do
        warn "Hidden account with a login shell: $u ($(getent passwd "$u" | cut -d: -f7))"
        if in_list "$u" "$all"; then continue; fi
        if ask "Delete hidden account $u?" n; then userdel -r "$u" 2>/dev/null; log "Deleted hidden $u"
        elif ask "Set $u shell to nologin and lock it?" y; then usermod -s /usr/sbin/nologin "$u"; passwd -l "$u" >/dev/null; log "Locked $u"; fi
    done
    for u in $(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd); do
        err "Extra UID 0 account: $u"
        if ask "Delete UID 0 account $u?" y; then userdel -f "$u" 2>/dev/null || sed -i "/^$u:/d" /etc/passwd /etc/shadow; log "Removed UID 0 account $u"; fi
    done
    for u in $(awk -F: '$4==0 && $1!="root"{print $1}' /etc/passwd); do
        warn "User $u has primary group root (GID 0)"
        ask "Change $u primary group to its own group?" y && { getent group "$u" >/dev/null || groupadd "$u"; usermod -g "$u" "$u"; log "Fixed GID of $u"; }
    done
    local spec name role
    for spec in $NEW_USERS; do
        name="${spec%%:*}"; role="${spec#*:}"
        if ! id "$name" >/dev/null 2>&1; then
            useradd -m -s /bin/bash "$name" && log "Created user $name"
            [ -n "$TEMP_PASS" ] && echo "$name:$TEMP_PASS" | chpasswd
        fi
        [ "$role" = "admin" ] && ADMINS="$ADMINS $name"
        [ "$role" != "admin" ] && USERS="$USERS $name"
    done
    local admgrp
    for admgrp in sudo adm wheel admin lpadmin; do
        getent group "$admgrp" >/dev/null || continue
        for u in $(getent group "$admgrp" | cut -d: -f4 | tr ',' ' '); do
            [ "$u" = "$SELF_USER" ] && continue
            if ! in_list "$u" "$ADMINS"; then
                if [ "$admgrp" = "lpadmin" ] || [ "$admgrp" = "adm" ]; then
                    ask "Remove non-admin $u from $admgrp?" y && gpasswd -d "$u" "$admgrp" >/dev/null && log "Removed $u from $admgrp"
                else
                    gpasswd -d "$u" "$admgrp" >/dev/null && log "Removed unauthorized admin $u from $admgrp"
                fi
            fi
        done
    done
    for u in $ADMINS; do
        id "$u" >/dev/null 2>&1 || { warn "Admin $u from README does not exist"; ask "Create admin $u?" y && useradd -m -s /bin/bash "$u" && { [ -n "$TEMP_PASS" ] && echo "$u:$TEMP_PASS" | chpasswd; log "Created $u"; }; }
        id "$u" >/dev/null 2>&1 && ! id -nG "$u" | grep -qw sudo && usermod -aG sudo "$u" && log "Added $u to sudo"
    done
    for u in $USERS; do
        id "$u" >/dev/null 2>&1 || { warn "User $u from README does not exist"; ask "Create user $u?" y && useradd -m -s /bin/bash "$u" && { [ -n "$TEMP_PASS" ] && echo "$u:$TEMP_PASS" | chpasswd; log "Created $u"; }; }
    done
    for spec in $NEW_GROUPS; do
        name="${spec%%:*}"; local members="${spec#*:}"
        getent group "$name" >/dev/null || { groupadd "$name"; log "Created group $name"; }
        [ "$members" != "$spec" ] && [ -n "$members" ] && gpasswd -M "$members" "$name" >/dev/null && log "Set $name members: $members"
    done
    for g in shadow root docker lxd disk kmem; do
        getent group "$g" >/dev/null || continue
        local mem; mem="$(getent group "$g" | cut -d: -f4)"
        [ -n "$mem" ] && warn "Group $g has members: $mem" && ask "Clear all members of $g?" y && gpasswd -M "" "$g" >/dev/null && log "Cleared $g"
    done
    for u in $(awk -F: '$2==""{print $1}' /etc/shadow); do
        err "$u has an empty password"
        [ "$u" = "$SELF_USER" ] && continue
        if [ -n "$TEMP_PASS" ]; then echo "$u:$TEMP_PASS" | chpasswd && log "Set password for $u"; else passwd -l "$u" >/dev/null; log "Locked $u"; fi
    done
    if [ -n "$TEMP_PASS" ] && ask "Set the temporary password on every human user except $SELF_USER?" y; then
        for u in $(human_users); do
            [ "$u" = "$SELF_USER" ] && continue
            echo "$u:$TEMP_PASS" | chpasswd && log "Password set for $u"
        done
        if ask "Force a password change at next login for those users (README task)?" n; then
            for u in $(human_users); do [ "$u" = "$SELF_USER" ] || chage -d 0 "$u"; done
            log "Forced password change at next login"
        fi
    fi
    for u in $(human_users); do
        chage -M 90 -m 2 -W 7 -I 30 "$u" 2>/dev/null
    done
    log "Password aging 90/2/7 applied to existing users"
    if command -v sudo >/dev/null && id -nG "$SELF_USER" 2>/dev/null | grep -qw sudo; then
        passwd -l root >/dev/null && log "Root password locked"
    else
        warn "Root not locked: $SELF_USER is not in the sudo group or sudo is missing. Fix that first, or you lose admin rights."
    fi
    for u in $(awk -F: '$3>0 && $3<1000 {print $1}' /etc/passwd); do
        case "$(getent passwd "$u" | cut -d: -f7)" in
            */nologin|*/false|/bin/sync|/sbin/shutdown|/sbin/halt) ;;
            *) in_list "$u" "$all" || { usermod -s /usr/sbin/nologin "$u" 2>/dev/null; log "Service account $u set to nologin"; } ;;
        esac
    done
    if getent passwd guest >/dev/null; then ask "Delete guest account?" y && userdel -r guest 2>/dev/null && log "Removed guest"; fi
}

m_password_policy() {
    hdr "Password, aging and lockout policy"
    bk /etc/login.defs /etc/pam.d/common-password /etc/pam.d/common-auth /etc/pam.d/common-account /etc/security/pwquality.conf /etc/security/faillock.conf
    set_space_kv /etc/login.defs PASS_MAX_DAYS 90
    set_space_kv /etc/login.defs PASS_MIN_DAYS 2
    set_space_kv /etc/login.defs PASS_WARN_AGE 7
    set_space_kv /etc/login.defs LOGIN_RETRIES 3
    set_space_kv /etc/login.defs LOGIN_TIMEOUT 60
    set_space_kv /etc/login.defs ENCRYPT_METHOD YESCRYPT
    set_space_kv /etc/login.defs UMASK 027
    set_space_kv /etc/login.defs FAILLOG_ENAB yes
    set_space_kv /etc/login.defs LOG_OK_LOGINS yes
    set_space_kv /etc/login.defs SYSLOG_SU_ENAB yes
    set_space_kv /etc/login.defs SYSLOG_SG_ENAB yes
    log "login.defs set"
    apt-get install -y -q libpam-pwquality cracklib-runtime >/dev/null 2>&1 && log "libpam-pwquality installed"
    touch /etc/security/opasswd; chown root:root /etc/security/opasswd; chmod 600 /etc/security/opasswd
    local f=/etc/security/pwquality.conf
    for kv in "minlen 12" "dcredit -1" "ucredit -1" "lcredit -1" "ocredit -1" "minclass 4" "maxrepeat 3" "maxsequence 3" "difok 3" "usercheck 1" "dictcheck 1" "enforcing 1" "retry 3"; do
        set_eq_kv "$f" "${kv%% *}" "${kv#* }" " = "
    done
    grep -q '^enforce_for_root' "$f" || echo "enforce_for_root" >> "$f"
    log "pwquality.conf set"
    local cp=/etc/pam.d/common-password
    if grep -q pam_pwquality.so "$cp"; then
        sed -i -E '/pam_pwquality\.so/ s/\s(retry|minlen|ucredit|lcredit|dcredit|ocredit|difok|reject_username|enforce_for_root)(=[^ ]*)?//g; /pam_pwquality\.so/ s/$/ retry=3 minlen=12 ucredit=-1 lcredit=-1 dcredit=-1 ocredit=-1 difok=3 reject_username enforce_for_root/' "$cp"
    else
        sed -i -E '0,/pam_unix\.so/ s/^(password\s+\[success=[0-9]+ default=ignore\]\s+pam_unix\.so)/password\trequisite\t\t\tpam_pwquality.so retry=3 minlen=12 ucredit=-1 lcredit=-1 dcredit=-1 ocredit=-1 difok=3 reject_username enforce_for_root\n\1/' "$cp"
    fi
    sed -i -E '/^password.*pam_unix\.so/ { s/\s(remember|minlen)=[0-9]+//g; s/\snullok//g; s/$/ remember=5 minlen=12/ }' "$cp"
    grep -qE '^password.*pam_unix\.so.*(sha512|yescrypt)' "$cp" || sed -i -E '/^password.*pam_unix\.so/ s/$/ yescrypt/' "$cp"
    log "common-password: pwquality, remember=5, minlen=12"
    sed -i -E 's/\s+nullok(_secure)?//g' /etc/pam.d/common-auth /etc/pam.d/common-password 2>/dev/null
    log "nullok removed"
    if [ -d /usr/share/pam-configs ] && [ -n "$(find /lib /usr/lib -name pam_faillock.so 2>/dev/null | head -1)" ]; then
        cat > /usr/share/pam-configs/faillock <<'EOF'
Name: Enforce failed login attempt counter
Default: yes
Priority: 0
Auth-Type: Primary
Auth:
	[default=die] pam_faillock.so authfail
EOF
        cat > /usr/share/pam-configs/faillock_notify <<'EOF'
Name: Notify on failed login attempts
Default: yes
Priority: 1024
Auth-Type: Primary
Auth:
	requisite pam_faillock.so preauth
EOF
        cat > /usr/share/pam-configs/faillock_reset <<'EOF'
Name: Reset failed login counter on success
Default: yes
Priority: 0
Auth-Type: Additional
Account:
	required pam_faillock.so
EOF
        DEBIAN_FRONTEND=noninteractive pam-auth-update --enable faillock faillock_notify faillock_reset --package >/dev/null 2>&1 || pam-auth-update --package >/dev/null 2>&1
        grep -q pam_faillock /etc/pam.d/common-auth && log "pam_faillock enabled" || warn "pam_faillock not in common-auth. Run: sudo pam-auth-update and tick the three faillock profiles"
        local fl=/etc/security/faillock.conf
        set_eq_kv "$fl" deny 5 " = "
        set_eq_kv "$fl" unlock_time 1800 " = "
        set_eq_kv "$fl" fail_interval 900 " = "
        grep -q '^audit' "$fl" || echo "audit" >> "$fl"
        log "faillock.conf: deny 5, unlock 1800, interval 900"
    elif ls /lib/*/security/pam_tally2.so /usr/lib/*/security/pam_tally2.so >/dev/null 2>&1; then
        warn "pam_faillock not found but pam_tally2 is (older release such as Mint 20). By hand: first auth line in common-auth 'auth required pam_tally2.so onerr=fail deny=5 unlock_time=1800', and 'account required pam_tally2.so' in common-account"
    else
        warn "pam_faillock not found; set lockout by hand"
    fi
    if grep -qE 'pam_tally2' /etc/pam.d/* && ! ls /lib/*/security/pam_tally2.so /usr/lib/*/security/pam_tally2.so >/dev/null 2>&1; then warn "pam_tally2 line found in /etc/pam.d but the module is missing; it can break logins: review it"; fi
    for f in /etc/pam.d/*; do
        grep -nE 'pam_permit\.so' "$f" | grep -vE '^\s*[0-9]+:\s*#' | grep -vE 'pam_permit.so\s*$' >/dev/null && warn "Check pam_permit in $f"
        grep -nE 'pam_exec\.so' "$f" >/dev/null && warn "pam_exec in $f: check what it runs"
    done
    log "Testing sudo still works is your job: open a new terminal and run sudo -k; sudo true"
}

m_sudo() {
    hdr "sudo and root access"
    bk /etc/sudoers /etc/sudoers.d
    local f tmp
    for f in /etc/sudoers /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        if grep -qE 'NOPASSWD|!authenticate|ALL\s*=\s*\(ALL(:ALL)?\)\s*ALL' "$f"; then
            grep -nE 'NOPASSWD|!authenticate' "$f" | while read -r line; do warn "$f: $line"; done
        fi
        tmp="$(mktemp)"
        sed -E 's/NOPASSWD:\s*//g; s/^(\s*Defaults\s+!authenticate.*)$/#\1/; s/!authenticate/authenticate/g; s/^(\s*Defaults\s+.*targetpw.*)$/#\1/; s/^(\s*Defaults\s+.*rootpw.*)$/#\1/; s/^(\s*Defaults\s+.*runaspw.*)$/#\1/; s/^(\s*Defaults\s+.*!use_pty.*)$/#\1/' "$f" > "$tmp"
        if visudo -c -f "$tmp" >/dev/null 2>&1; then cat "$tmp" > "$f"; log "Cleaned $f"; else err "visudo rejected changes for $f; left as is"; fi
        rm -f "$tmp"
    done
    for f in /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        [ "$(basename "$f")" = "README" ] && continue
        warn "Drop-in sudoers file: $f"
        sed 's/^/    /' "$f"
        ask "Delete $f?" n && rm -f "$f" && log "Deleted $f"
    done
    grep -vE '^\s*(#|$|Defaults|%sudo|%admin|root|@includedir|#includedir|Cmnd_Alias|User_Alias|Host_Alias|Runas_Alias)' /etc/sudoers | while read -r line; do warn "Unusual sudoers line: $line"; done
    grep -qE '^Defaults\s+use_pty' /etc/sudoers || { tmp="$(mktemp)"; cp /etc/sudoers "$tmp"; printf 'Defaults\tuse_pty\nDefaults\tlogfile="/var/log/sudo.log"\n' >> "$tmp"; visudo -c -f "$tmp" >/dev/null 2>&1 && cat "$tmp" > /etc/sudoers; rm -f "$tmp"; }
    chown root:root /etc/sudoers; chmod 440 /etc/sudoers
    [ -d /etc/sudoers.d ] && { chown root:root /etc/sudoers.d/* 2>/dev/null; chmod 440 /etc/sudoers.d/* 2>/dev/null; chmod 755 /etc/sudoers.d; }
    [ -e /etc/subdoers ] && rm -f /etc/subdoers
    if grep -qE '^\s*auth\s+sufficient\s+pam_rootok' /etc/pam.d/su; then :; fi
    grep -qE '^\s*auth\s+required\s+pam_wheel\.so' /etc/pam.d/su || { ask "Restrict su to the sudo group (pam_wheel)?" n && sed -i '/pam_rootok.so/a auth       required   pam_wheel.so use_uid group=sudo' /etc/pam.d/su && log "su restricted to sudo group"; }
    log "sudoers permissions 440"
}

m_perms() {
    hdr "File permissions"
    bk /etc/passwd /etc/shadow /etc/group /etc/gshadow
    chattr -i /etc/passwd /etc/shadow /etc/group /etc/gshadow /etc/sudoers 2>/dev/null
    chown root:root /etc/passwd /etc/group; chmod 644 /etc/passwd /etc/group
    chown root:shadow /etc/shadow /etc/gshadow; chmod 640 /etc/shadow /etc/gshadow
    for f in /etc/passwd- /etc/group-; do [ -f "$f" ] && chown root:root "$f" && chmod 644 "$f"; done
    for f in /etc/shadow- /etc/gshadow-; do [ -f "$f" ] && chown root:shadow "$f" && chmod 640 "$f"; done
    [ -f /etc/ssh/sshd_config ] && chown root:root /etc/ssh/sshd_config && chmod 600 /etc/ssh/sshd_config
    for k in /etc/ssh/ssh_host_*_key; do [ -f "$k" ] && chmod 600 "$k"; done
    for k in /etc/ssh/ssh_host_*_key.pub; do [ -f "$k" ] && chmod 644 "$k"; done
    [ -f /etc/crontab ] && chown root:root /etc/crontab && chmod 600 /etc/crontab
    for d in /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /etc/cron.d; do [ -d "$d" ] && chown root:root "$d" && chmod 700 "$d"; done
    rm -f /etc/cron.deny /etc/at.deny; echo root > /etc/cron.allow; echo root > /etc/at.allow; chmod 600 /etc/cron.allow /etc/at.allow
    for g in /boot/grub/grub.cfg /boot/grub2/grub.cfg; do [ -f "$g" ] && chown root:root "$g" && chmod 600 "$g"; done
    chmod 1777 /tmp /var/tmp 2>/dev/null
    chmod 700 /root
    chmod 644 /etc/hosts /etc/hosts.allow /etc/hosts.deny /etc/issue /etc/issue.net /etc/motd 2>/dev/null
    chmod 600 /etc/security/opasswd 2>/dev/null
    chmod 640 /var/log/auth.log /var/log/syslog 2>/dev/null
    for h in /home/*; do
        [ -d "$h" ] || continue
        local o; o="$(basename "$h")"
        id "$o" >/dev/null 2>&1 && chown "$o":"$o" "$h" 2>/dev/null
        chmod 750 "$h"
        [ -d "$h/.ssh" ] && chmod 700 "$h/.ssh" && chmod 600 "$h"/.ssh/* 2>/dev/null && chmod 644 "$h"/.ssh/*.pub 2>/dev/null
    done
    log "Core file permissions set"
    local ww
    ww="$(find /etc /home /root /usr/local /opt /srv /var/www -xdev -type f -perm -0002 2>/dev/null)"
    if [ -n "$ww" ]; then
        echo "$ww" | sed 's/^/    /'
        ask "Remove world-write from those files?" y && echo "$ww" | xargs -r -d '\n' chmod o-w && log "World-write removed"
    fi
    local allowed_suid="/usr/bin/sudo /usr/bin/su /usr/bin/passwd /usr/bin/chsh /usr/bin/chfn /usr/bin/gpasswd /usr/bin/newgrp /usr/bin/mount /usr/bin/umount /usr/bin/pkexec /usr/bin/fusermount /usr/bin/fusermount3 /usr/bin/crontab /usr/bin/at /usr/lib/dbus-1.0/dbus-daemon-launch-helper /usr/lib/openssh/ssh-keysign /usr/lib/policykit-1/polkit-agent-helper-1 /usr/libexec/polkit-agent-helper-1 /usr/lib/xorg/Xorg.wrap /usr/sbin/pppd /usr/lib/eject/dmcrypt-get-device /usr/bin/ntfs-3g /usr/sbin/mount.cifs /usr/sbin/mount.nfs /usr/lib/snapd/snap-confine /usr/sbin/unix_chkpwd /usr/bin/expiry /usr/bin/chage /usr/bin/ssh-agent /usr/bin/wall /usr/bin/write.ul /usr/bin/bsd-write /usr/bin/dotlockfile /usr/sbin/postdrop /usr/sbin/postqueue /usr/bin/mlocate /usr/bin/plocate /usr/sbin/pam_extrausers_chkpwd /usr/lib/x86_64-linux-gnu/utempter/utempter /usr/bin/vmware-user-suid-wrapper /usr/lib/chromium/chrome-sandbox /opt/google/chrome/chrome-sandbox /usr/lib/xorg/Xorg /usr/bin/Xorg /usr/libexec/xorg/Xorg.wrap /usr/sbin/exim4 /usr/bin/staprun /usr/lib/mysql/plugin/auth_pam_tool_dir/auth_pam_tool"
    local f
    while read -r f; do
        [ -z "$f" ] && continue
        in_list "$f" "$allowed_suid" && continue
        in_list "$(readlink -f "$f")" "$allowed_suid" && continue
        warn "Unusual SUID/SGID: $f"
        ask "Remove SUID/SGID from $f?" y && chmod u-s,g-s "$f" && log "Stripped SUID/SGID $f"
    done < <(find / -xdev \( -perm -4000 -o -perm -2000 \) -type f 2>/dev/null | grep -vE '^/(proc|sys|snap|var/lib)/')
    while read -r line; do
        [ -z "$line" ] && continue
        f="${line%% *}"
        case "$f" in */ping|*/mtr-packet|*/gst-ptp-helper|*/dumpcap|*/arping|*/traceroute6.iputils|*/clockdiff) continue;; esac
        warn "File capability: $line"
        ask "Remove capabilities from $f?" y && setcap -r "$f" && log "Removed caps $f"
    done < <(getcap -r / 2>/dev/null)
    local un; un="$(find / -xdev \( -nouser -o -nogroup \) ! -path '/proc/*' 2>/dev/null | head -50)"
    [ -n "$un" ] && { warn "Unowned files (first 50):"; echo "$un" | sed 's/^/    /'; ask "Give them to root:root?" n && echo "$un" | xargs -r -d '\n' chown root:root; }
}

m_sysctl() {
    hdr "Kernel and network settings"
    local f=/etc/sysctl.d/99-zz-cyberpatriot.conf
    bk /etc/sysctl.conf /etc/sysctl.d
    cat > "$f" <<'EOF'
kernel.randomize_va_space = 2
kernel.sysrq = 0
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
kernel.yama.ptrace_scope = 1
kernel.core_uses_pid = 1
kernel.ctrl-alt-del = 0
kernel.unprivileged_bpf_disabled = 1
kernel.perf_event_paranoid = 3
kernel.kexec_load_disabled = 1
dev.tty.ldisc_autoload = 0
vm.unprivileged_userfaultfd = 0
vm.mmap_min_addr = 65536
net.core.bpf_jit_harden = 2
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
net.ipv4.ip_forward = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_timestamps = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_synack_retries = 2
net.ipv6.conf.all.forwarding = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
EOF
    if ask "Disable IPv6 too (skip if a critical service listens on IPv6)?" n; then
        printf 'net.ipv6.conf.all.disable_ipv6 = 1\nnet.ipv6.conf.default.disable_ipv6 = 1\nnet.ipv6.conf.lo.disable_ipv6 = 1\n' >> "$f"
    fi
    local key other
    for key in $(awk -F= '/=/{gsub(/ /,"",$1);print $1}' "$f"); do
        for other in /etc/sysctl.conf /etc/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /run/sysctl.d/*.conf; do
            [ -f "$other" ] && [ "$other" != "$f" ] || continue
            if grep -qE "^\s*${key//./\\.}\s*=" "$other"; then sed -i -E "s|^(\s*${key//./\\.}\s*=.*)|#\1|" "$other"; fi
        done
    done
    sysctl --system >/dev/null 2>&1
    log "sysctl applied: $(sysctl -n kernel.randomize_va_space) ASLR, $(sysctl -n net.ipv4.tcp_syncookies) syncookies, $(sysctl -n net.ipv4.ip_forward) ip_forward, $(sysctl -n kernel.sysrq) sysrq"
    if ! grep -qE '^\*\s+hard\s+core\s+0' /etc/security/limits.conf; then echo "*    hard    core    0" >> /etc/security/limits.conf; fi
    mkdir -p /etc/systemd/coredump.conf.d; printf '[Coredump]\nStorage=none\nProcessSizeMax=0\n' > /etc/systemd/coredump.conf.d/disable.conf
    systemctl mask ctrl-alt-del.target >/dev/null 2>&1 && log "Ctrl-Alt-Del reboot masked"
    if ask "Block USB storage and rare network/file system modules?" y; then
        cat > /etc/modprobe.d/cyberpatriot.conf <<'EOF'
install usb-storage /bin/false
install cramfs /bin/false
install freevxfs /bin/false
install jffs2 /bin/false
install hfs /bin/false
install hfsplus /bin/false
install udf /bin/false
install dccp /bin/false
install sctp /bin/false
install rds /bin/false
install tipc /bin/false
EOF
        log "Modules blacklisted"
    fi
}

m_firewall() {
    hdr "Firewall (UFW)"
    pkg_installed ufw || apt-get install -y -q ufw >/dev/null 2>&1
    pkg_installed gufw || apt-get install -y -q gufw >/dev/null 2>&1
    if pkg_installed firewalld && ! is_critical firewalld; then systemctl disable --now firewalld >/dev/null 2>&1; apt-get purge -y -q firewalld >/dev/null 2>&1; log "firewalld removed"; fi
    if pkg_installed iptables-persistent; then warn "iptables-persistent installed: check /etc/iptables/rules.v4 for odd ACCEPT rules"; fi
    bk /etc/ufw /etc/default/ufw
    set_eq_kv /etc/default/ufw IPV6 yes
    ufw status numbered 2>/dev/null | grep -E 'ALLOW' | while read -r l; do warn "Existing rule: $l"; done
    if ask "Reset UFW rules to a clean state first (removes planted allow rules)?" y; then ufw --force reset >/dev/null; log "UFW reset"; fi
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    ufw default deny routed >/dev/null
    is_critical ssh && ufw allow 22/tcp >/dev/null && log "Allowed SSH 22/tcp"
    is_critical ftp && { ufw allow 21/tcp >/dev/null; ufw allow 40000:40100/tcp >/dev/null; log "Allowed FTP 21 and passive 40000-40100"; }
    { is_critical apache || is_critical nginx; } && { ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; log "Allowed HTTP/HTTPS"; }
    is_critical mysql && ask "Allow MySQL 3306 from the network (README says remote DB access)?" n && ufw allow 3306/tcp >/dev/null
    is_critical postgresql && ask "Allow PostgreSQL 5432 from the network?" n && ufw allow 5432/tcp >/dev/null
    is_critical samba && { ufw allow 139/tcp >/dev/null; ufw allow 445/tcp >/dev/null; ufw allow 137:138/udp >/dev/null; log "Allowed Samba"; }
    is_critical nfs && { ufw allow 2049 >/dev/null; ufw allow 111 >/dev/null; }
    is_critical postfix && { ufw allow 25/tcp >/dev/null; ufw allow 587/tcp >/dev/null; log "Allowed SMTP"; }
    is_critical dovecot && { ufw allow 143/tcp >/dev/null; ufw allow 993/tcp >/dev/null; ufw allow 110/tcp >/dev/null; ufw allow 995/tcp >/dev/null; }
    is_critical bind9 && ufw allow 53 >/dev/null
    is_critical cups && ufw allow 631/tcp >/dev/null
    is_critical vnc && ufw allow 5900/tcp >/dev/null
    is_critical xrdp && ufw allow 3389/tcp >/dev/null
    is_critical squid && ufw allow 3128/tcp >/dev/null
    local p; for p in $ALLOW_PORTS; do ufw allow "$p" >/dev/null && log "Allowed $p"; done
    is_critical ssh && ufw limit 22/tcp >/dev/null
    ufw logging on >/dev/null; ufw logging medium >/dev/null 2>&1
    ufw --force enable >/dev/null
    systemctl enable --now ufw >/dev/null 2>&1
    ufw status verbose | sed 's/^/    /'
}

harden_ssh() {
    local c=/etc/ssh/sshd_config
    bk /etc/ssh
    set_space_kv "$c" PermitRootLogin no
    set_space_kv "$c" PermitEmptyPasswords no
    set_space_kv "$c" PasswordAuthentication yes
    set_space_kv "$c" PubkeyAuthentication yes
    set_space_kv "$c" KbdInteractiveAuthentication no
    set_space_kv "$c" ChallengeResponseAuthentication no
    set_space_kv "$c" HostbasedAuthentication no
    set_space_kv "$c" IgnoreRhosts yes
    set_space_kv "$c" PermitUserEnvironment no
    set_space_kv "$c" X11Forwarding no
    set_space_kv "$c" AllowTcpForwarding no
    set_space_kv "$c" AllowAgentForwarding no
    set_space_kv "$c" PermitTunnel no
    set_space_kv "$c" GatewayPorts no
    set_space_kv "$c" MaxAuthTries 4
    set_space_kv "$c" MaxSessions 4
    set_space_kv "$c" MaxStartups 10:30:60
    set_space_kv "$c" LoginGraceTime 60
    set_space_kv "$c" ClientAliveInterval 300
    set_space_kv "$c" ClientAliveCountMax 2
    set_space_kv "$c" UsePAM yes
    set_space_kv "$c" StrictModes yes
    set_space_kv "$c" LogLevel VERBOSE
    set_space_kv "$c" SyslogFacility AUTH
    set_space_kv "$c" UseDNS no
    set_space_kv "$c" Banner /etc/issue.net
    set_space_kv "$c" Ciphers "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr"
    set_space_kv "$c" MACs "hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512,hmac-sha2-256"
    set_space_kv "$c" KexAlgorithms "curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group-exchange-sha256"
    sed -i -E '/^\s*(Protocol|UsePrivilegeSeparation|RSAAuthentication|RhostsRSAAuthentication|ServerKeyBits|KeyRegenerationInterval)\s/Id' "$c"
    if grep -qE '^\s*(AllowUsers|DenyUsers|AllowGroups|DenyGroups)' "$c"; then
        warn "sshd has AllowUsers/DenyUsers lines:"; grep -nE '^\s*(AllowUsers|DenyUsers|AllowGroups|DenyGroups)' "$c" | sed 's/^/    /'
        ask "Remove them (README says all authorized users use SSH)?" n && sed -i -E '/^\s*(AllowUsers|DenyUsers|AllowGroups|DenyGroups)/d' "$c"
    fi
    local d
    for d in /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$d" ] || continue
        sed -i -E 's/^\s*(PermitRootLogin|PermitEmptyPasswords|PasswordAuthentication|X11Forwarding|AllowTcpForwarding|PermitUserEnvironment|HostbasedAuthentication|IgnoreRhosts|MaxAuthTries|UsePAM)\s/#&/I' "$d"
        log "Neutralized overrides in $d"
    done
    for d in /root /home/*; do
        [ -f "$d/.ssh/authorized_keys" ] || continue
        warn "authorized_keys in $d:"; sed 's/^/    /' "$d/.ssh/authorized_keys"
        ask "Empty $d/.ssh/authorized_keys?" n && : > "$d/.ssh/authorized_keys"
    done
    [ -f /etc/ssh/ssh_config ] && { sed -i -E 's/^\s*(ForwardX11|ForwardAgent)\s+yes/\1 no/I' /etc/ssh/ssh_config; }
    find / -xdev -name '.rhosts' -o -name '.shosts' -o -name 'hosts.equiv' -o -name 'shosts.equiv' 2>/dev/null | while read -r r; do warn "Removing $r"; rm -f "$r"; done
    if sshd -t 2>/dev/null; then systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; systemctl enable ssh >/dev/null 2>&1; log "sshd hardened and restarted"; else err "sshd -t failed, restoring backup"; sshd -t; cp -a "$BACKUP/etc/ssh/sshd_config" "$c"; systemctl restart ssh 2>/dev/null; fi
    apt-get install -y -q --only-upgrade openssh-server >/dev/null 2>&1
}

harden_vsftpd() {
    local c=/etc/vsftpd.conf
    [ -f "$c" ] || return
    bk "$c"
    set_eq_kv "$c" anonymous_enable NO
    set_eq_kv "$c" local_enable YES
    if ask "Do FTP users need to upload files (README)?" y; then set_eq_kv "$c" write_enable YES; else set_eq_kv "$c" write_enable NO; fi
    set_eq_kv "$c" anon_upload_enable NO
    set_eq_kv "$c" anon_mkdir_write_enable NO
    set_eq_kv "$c" anon_other_write_enable NO
    set_eq_kv "$c" no_anon_password NO
    set_eq_kv "$c" chroot_local_user YES
    set_eq_kv "$c" allow_writeable_chroot YES
    set_eq_kv "$c" xferlog_enable YES
    set_eq_kv "$c" xferlog_std_format YES
    set_eq_kv "$c" log_ftp_protocol YES
    set_eq_kv "$c" dual_log_enable YES
    set_eq_kv "$c" hide_ids YES
    set_eq_kv "$c" ls_recurse_enable NO
    set_eq_kv "$c" ascii_upload_enable NO
    set_eq_kv "$c" ascii_download_enable NO
    set_eq_kv "$c" ftpd_banner "Authorized users only."
    set_eq_kv "$c" pasv_enable YES
    set_eq_kv "$c" pasv_min_port 40000
    set_eq_kv "$c" pasv_max_port 40100
    set_eq_kv "$c" local_umask 022
    set_eq_kv "$c" listen YES
    set_eq_kv "$c" listen_ipv6 NO
    set_eq_kv "$c" userlist_enable YES
    set_eq_kv "$c" userlist_deny YES
    if [ -f /etc/ssl/certs/ssl-cert-snakeoil.pem ] && ask "Enable FTPS with the snakeoil cert (test a login after)?" y; then
        set_eq_kv "$c" ssl_enable YES
        set_eq_kv "$c" rsa_cert_file /etc/ssl/certs/ssl-cert-snakeoil.pem
        set_eq_kv "$c" rsa_private_key_file /etc/ssl/private/ssl-cert-snakeoil.key
        set_eq_kv "$c" allow_anon_ssl NO
        set_eq_kv "$c" force_local_data_ssl YES
        set_eq_kv "$c" force_local_logins_ssl YES
        set_eq_kv "$c" ssl_tlsv1 NO
        set_eq_kv "$c" ssl_sslv2 NO
        set_eq_kv "$c" ssl_sslv3 NO
        set_eq_kv "$c" require_ssl_reuse NO
        set_eq_kv "$c" ssl_ciphers HIGH
    fi
    local root; root="$(grep -E '^\s*(local_root|anon_root)' "$c" | cut -d= -f2)"
    for d in /srv/ftp $root; do [ -d "$d" ] && chmod -R o-w "$d" && log "Removed world-write under $d"; done
    apt-get install -y -q --only-upgrade vsftpd >/dev/null 2>&1
    systemctl restart vsftpd && systemctl enable vsftpd >/dev/null 2>&1 && log "vsftpd hardened and running" || { err "vsftpd failed to start, restoring config"; cp -a "$BACKUP$c" "$c"; systemctl restart vsftpd; }
}

harden_pureftpd_proftpd() {
    if [ -d /etc/pure-ftpd/conf ]; then
        bk /etc/pure-ftpd
        echo yes > /etc/pure-ftpd/conf/NoAnonymous
        echo yes > /etc/pure-ftpd/conf/ChrootEveryone
        echo 1 > /etc/pure-ftpd/conf/TLS
        echo yes > /etc/pure-ftpd/conf/ProhibitDotFilesWrite
        echo 1000 > /etc/pure-ftpd/conf/MinUID
        systemctl restart pure-ftpd 2>/dev/null && log "pure-ftpd hardened"
    fi
    if [ -f /etc/proftpd/proftpd.conf ]; then
        bk /etc/proftpd
        sed -i -E '/<Anonymous/,/<\/Anonymous>/ s/^/#/' /etc/proftpd/proftpd.conf
        set_space_kv /etc/proftpd/proftpd.conf DefaultRoot "~"
        set_space_kv /etc/proftpd/proftpd.conf ServerIdent "off"
        set_space_kv /etc/proftpd/proftpd.conf RootLogin "off"
        systemctl restart proftpd 2>/dev/null && log "proftpd hardened"
    fi
}

harden_apache() {
    [ -d /etc/apache2 ] || return
    bk /etc/apache2
    local s=/etc/apache2/conf-available/security.conf
    set_space_kv "$s" ServerTokens Prod
    set_space_kv "$s" ServerSignature Off
    set_space_kv "$s" TraceEnable Off
    grep -q 'X-Frame-Options' "$s" || printf 'Header always set X-Frame-Options "SAMEORIGIN"\nHeader always set X-Content-Type-Options "nosniff"\nHeader always set X-XSS-Protection "1; mode=block"\nFileETag None\n' >> "$s"
    a2enmod headers >/dev/null 2>&1
    a2enconf security >/dev/null 2>&1
    ask "Disable autoindex, status, info, userdir and cgi modules?" y && for m in autoindex status info userdir cgi cgid dav dav_fs; do a2dismod -f "$m" >/dev/null 2>&1; done
    sed -i -E 's/(Options[^#\n]*)\+?Indexes/\1-Indexes/; s/Options -Indexes -Indexes/Options -Indexes/' /etc/apache2/apache2.conf /etc/apache2/sites-available/*.conf 2>/dev/null
    sed -i -E 's/^(\s*Options\s+)Indexes(\s|$)/\1-Indexes\2/' /etc/apache2/apache2.conf /etc/apache2/sites-available/*.conf 2>/dev/null
    sed -i -E 's/^(\s*Options.*)FollowSymLinks/\1SymLinksIfOwnerMatch/' /etc/apache2/apache2.conf 2>/dev/null
    grep -qE '^\s*LimitRequestBody' /etc/apache2/apache2.conf || echo "LimitRequestBody 10485760" >> /etc/apache2/apache2.conf
    set_space_kv /etc/apache2/apache2.conf Timeout 60
    set_space_kv /etc/apache2/apache2.conf KeepAliveTimeout 5
    for site in /etc/apache2/sites-available/*.conf; do
        grep -q 'ErrorLog' "$site" || sed -i -E '0,/<VirtualHost/ s|(<VirtualHost[^>]*>)|\1\n\tErrorLog ${APACHE_LOG_DIR}/error.log\n\tCustomLog ${APACHE_LOG_DIR}/access.log combined|' "$site"
    done
    grep -qE '^export APACHE_RUN_USER=www-data' /etc/apache2/envvars || sed -i -E 's/^export APACHE_RUN_USER=.*/export APACHE_RUN_USER=www-data/; s/^export APACHE_RUN_GROUP=.*/export APACHE_RUN_GROUP=www-data/' /etc/apache2/envvars
    if ask "Install mod_security (libapache2-mod-security2) in detection mode?" n; then apt-get install -y -q libapache2-mod-security2 >/dev/null 2>&1 && cp -n /etc/modsecurity/modsecurity.conf-recommended /etc/modsecurity/modsecurity.conf 2>/dev/null; fi
    apt-get install -y -q --only-upgrade apache2 >/dev/null 2>&1
    if apache2ctl configtest >/dev/null 2>&1; then systemctl reload apache2 || systemctl restart apache2; log "Apache hardened. Load http://localhost now."; else err "apache2ctl configtest failed:"; apache2ctl configtest; fi
}

harden_nginx() {
    [ -d /etc/nginx ] || return
    bk /etc/nginx
    local n=/etc/nginx/nginx.conf
    grep -qE '^\s*server_tokens' "$n" && sed -i -E 's/^\s*#?\s*server_tokens.*/\tserver_tokens off;/' "$n" || sed -i -E '0,/http\s*\{/ s//http {\n\tserver_tokens off;/' "$n"
    sed -i -E 's/^(\s*)#\s*server_tokens off;/\1server_tokens off;/' "$n"
    grep -qE '^\s*access_log\s+/var/log/nginx/access.log' "$n" || sed -i -E '0,/http\s*\{/ s//http {\n\taccess_log \/var\/log\/nginx\/access.log;/' "$n"
    grep -qE '^\s*error_log\s+/var/log/nginx/error.log' "$n" || sed -i -E '1i error_log /var/log/nginx/error.log;' "$n"
    sed -i -E 's/^(\s*)access_log\s+off;/\1access_log \/var\/log\/nginx\/access.log;/' /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf 2>/dev/null
    sed -i -E 's/^(\s*)error_log\s+\/dev\/null[^;]*;/\1error_log \/var\/log\/nginx\/error.log;/' /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf "$n" 2>/dev/null
    sed -i -E 's/autoindex\s+on;/autoindex off;/' /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf "$n" 2>/dev/null
    grep -q 'X-Frame-Options' "$n" || sed -i -E '0,/server_tokens off;/ s//server_tokens off;\n\tadd_header X-Frame-Options SAMEORIGIN;\n\tadd_header X-Content-Type-Options nosniff;/' "$n"
    for s in /etc/nginx/sites-enabled/*; do
        [ -f "$s" ] || continue
        grep -q 'location ~ /\\.' "$s" || sed -i -E '0,/server\s*\{/ s//server {\n\tlocation ~ \/\\.(?!well-known) { deny all; }/' "$s"
    done
    mkdir -p /var/log/nginx; chown www-data:adm /var/log/nginx 2>/dev/null
    apt-get install -y -q --only-upgrade nginx >/dev/null 2>&1
    if nginx -t >/dev/null 2>&1; then systemctl reload nginx || systemctl restart nginx; log "Nginx hardened. Load http://localhost now."; else err "nginx -t failed, restoring"; nginx -t; cp -a "$BACKUP/etc/nginx/." /etc/nginx/; systemctl restart nginx; fi
}

harden_php() {
    local ini
    for ini in /etc/php/*/apache2/php.ini /etc/php/*/fpm/php.ini /etc/php/*/cli/php.ini; do
        [ -f "$ini" ] || continue
        bk "$ini"
        set_eq_kv "$ini" expose_php Off " = "
        set_eq_kv "$ini" display_errors Off " = "
        set_eq_kv "$ini" display_startup_errors Off " = "
        set_eq_kv "$ini" log_errors On " = "
        set_eq_kv "$ini" allow_url_fopen Off " = "
        set_eq_kv "$ini" allow_url_include Off " = "
        set_eq_kv "$ini" file_uploads On " = "
        set_eq_kv "$ini" upload_max_filesize 2M " = "
        set_eq_kv "$ini" max_execution_time 30 " = "
        set_eq_kv "$ini" max_input_time 30 " = "
        set_eq_kv "$ini" memory_limit 128M " = "
        set_eq_kv "$ini" session.cookie_httponly 1 " = "
        set_eq_kv "$ini" session.use_strict_mode 1 " = "
        set_eq_kv "$ini" session.use_only_cookies 1 " = "
        set_eq_kv "$ini" session.cookie_samesite Strict " = "
        set_eq_kv "$ini" enable_dl Off " = "
        set_eq_kv "$ini" register_globals Off " = "
        if ask "Set disable_functions in $ini (test the web app after)?" y; then
            set_eq_kv "$ini" disable_functions "exec,passthru,shell_exec,system,proc_open,popen,pcntl_exec,show_source" " = "
        fi
        log "Hardened $ini"
    done
    systemctl restart apache2 2>/dev/null; for f in /lib/systemd/system/php*-fpm.service; do [ -f "$f" ] && systemctl restart "$(basename "$f" .service)"; done
}

harden_mysql() {
    local cnf=""
    for c in /etc/mysql/mysql.conf.d/mysqld.cnf /etc/mysql/mariadb.conf.d/50-server.cnf; do [ -f "$c" ] && cnf="$c"; done
    [ -n "$cnf" ] || return
    bk /etc/mysql
    grep -rn 'skip-grant-tables\|skip_grant_tables' /etc/mysql && { grep -rlZ 'skip.grant.tables' /etc/mysql | xargs -0 -r sed -i -E 's/^(\s*skip[-_]grant[-_]tables)/#\1/'; log "Removed skip-grant-tables"; }
    if ask "Bind MySQL to 127.0.0.1 only (only a local app uses it)?" y; then set_eq_kv "$cnf" bind-address 127.0.0.1 " = "; fi
    set_eq_kv "$cnf" local-infile 0 " = "
    set_eq_kv "$cnf" symbolic-links 0 " = "
    set_eq_kv "$cnf" skip-show-database "" ""
    sed -i -E 's/^skip-show-database$/skip-show-database/' "$cnf"
    set_eq_kv "$cnf" log_error /var/log/mysql/error.log " = "
    systemctl restart mysql 2>/dev/null || systemctl restart mariadb 2>/dev/null
    if command -v mysql >/dev/null; then
        mysql -e "SELECT user,host,plugin FROM mysql.user;" 2>/dev/null | sed 's/^/    /'
        mysql -e "DELETE FROM mysql.user WHERE User='';" 2>/dev/null
        mysql -e "DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1');" 2>/dev/null
        mysql -e "DROP DATABASE IF EXISTS test; DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%'; FLUSH PRIVILEGES;" 2>/dev/null
        mysql -e "SELECT user,host FROM mysql.user WHERE host='%';" 2>/dev/null | sed 's/^/    remote-capable: /'
        log "MySQL anonymous users, remote root and test DB removed. Do not change the app DB password without updating its config."
    fi
    apt-get install -y -q --only-upgrade mysql-server mariadb-server >/dev/null 2>&1
}

harden_postgres() {
    local h
    for h in /etc/postgresql/*/main/pg_hba.conf; do
        [ -f "$h" ] || continue
        bk "$h"
        grep -nE '\btrust\b' "$h" | grep -v '^\s*#' && sed -i -E '/^\s*[^#].*\btrust\b/ s/\btrust\b/scram-sha-256/' "$h" && log "Replaced trust auth in $h"
        local pc="${h%pg_hba.conf}postgresql.conf"
        set_eq_kv "$pc" listen_addresses "'localhost'" " = "
        set_eq_kv "$pc" password_encryption scram-sha-256 " = "
        set_eq_kv "$pc" log_connections on " = "
        set_eq_kv "$pc" log_disconnections on " = "
        set_eq_kv "$pc" ssl on " = "
    done
    systemctl restart postgresql 2>/dev/null
}

harden_samba() {
    local c=/etc/samba/smb.conf
    [ -f "$c" ] || return
    bk "$c"
    set_ini "$c" global "server min protocol" "SMB2_10"
    set_ini "$c" global "client min protocol" "SMB2_10"
    set_ini "$c" global "server signing" "mandatory"
    set_ini "$c" global "restrict anonymous" "2"
    set_ini "$c" global "map to guest" "never"
    set_ini "$c" global "usershare allow guests" "no"
    set_ini "$c" global "ntlm auth" "ntlmv2-only"
    set_ini "$c" global "smb encrypt" "desired"
    set_ini "$c" global "log level" "2"
    sed -i -E 's/^(\s*)(guest ok|public)\s*=\s*yes/\1\2 = no/I; s/^(\s*)(writable|writeable)\s*=\s*yes/\1\2 = yes/I' "$c"
    grep -nE '^\s*\[' "$c" | sed 's/^/    share: /'
    warn "Review each share above against the README; remove any it does not list"
    testparm -s >/dev/null 2>&1 && { systemctl restart smbd nmbd 2>/dev/null; log "Samba hardened"; } || err "testparm failed"
}

harden_postfix() {
    command -v postconf >/dev/null || return
    bk /etc/postfix
    postconf -e 'mynetworks = 127.0.0.0/8 [::ffff:127.0.0.0]/104 [::1]/128'
    postconf -e 'smtpd_relay_restrictions = permit_mynetworks, permit_sasl_authenticated, reject_unauth_destination'
    postconf -e 'smtpd_recipient_restrictions = permit_mynetworks, permit_sasl_authenticated, reject_unauth_destination'
    postconf -e 'disable_vrfy_command = yes'
    postconf -e 'smtpd_helo_required = yes'
    postconf -e 'smtpd_banner = $myhostname ESMTP'
    postconf -e 'smtpd_tls_security_level = may'
    postconf -e 'smtpd_tls_auth_only = yes'
    postconf -e 'smtpd_tls_protocols = !SSLv2, !SSLv3, !TLSv1, !TLSv1.1'
    postconf -e 'inet_interfaces = all'
    postfix check && systemctl reload postfix && log "Postfix hardened (no open relay)"
    if [ -f /etc/dovecot/conf.d/10-auth.conf ]; then
        bk /etc/dovecot
        set_eq_kv /etc/dovecot/conf.d/10-auth.conf disable_plaintext_auth yes " = "
        [ -f /etc/dovecot/conf.d/10-ssl.conf ] && { set_eq_kv /etc/dovecot/conf.d/10-ssl.conf ssl required " = "; set_eq_kv /etc/dovecot/conf.d/10-ssl.conf ssl_min_protocol TLSv1.2 " = "; }
        systemctl restart dovecot 2>/dev/null && log "Dovecot hardened"
    fi
}

harden_bind() {
    local o=/etc/bind/named.conf.options
    [ -f "$o" ] || return
    bk /etc/bind
    grep -q 'version "none"' "$o" || sed -i -E '0,/options\s*\{/ s//options {\n\tversion "none";\n\tallow-transfer { none; };\n\trecursion no;\n\tallow-query-cache { localhost; };/' "$o"
    named-checkconf && systemctl restart bind9 named 2>/dev/null && log "BIND hardened"
}

harden_squid() {
    local c=/etc/squid/squid.conf
    [ -f "$c" ] || return
    bk "$c"
    sed -i -E 's/^\s*http_access allow all/http_access deny all/' "$c"
    grep -q '^via off' "$c" || echo "via off" >> "$c"
    grep -q '^forwarded_for delete' "$c" || echo "forwarded_for delete" >> "$c"
    grep -q '^httpd_suppress_version_string on' "$c" || echo "httpd_suppress_version_string on" >> "$c"
    squid -k parse >/dev/null 2>&1 && systemctl restart squid && log "Squid hardened"
}

web_shells() {
    [ -d /var/www ] || return
    local hits
    hits="$(grep -rnlE '(eval|assert|system|exec|shell_exec|passthru|popen|proc_open|fsockopen|pcntl_exec|base64_decode|str_rot13|gzinflate)\s*\(' /var/www --include='*.php' --include='*.phtml' --include='*.php5' --include='*.inc' 2>/dev/null)"
    [ -z "$hits" ] && return
    warn "Possible web shells (read each before deleting; the app's own files may match):"
    local f
    for f in $hits; do
        echo "    $f"; grep -nE '(eval|system|exec|shell_exec|passthru|popen|proc_open|fsockopen)\s*\(' "$f" | head -3 | sed 's/^/        /'
        ask "Delete $f?" n && { bk "$f"; rm -f "$f"; log "Deleted $f"; }
    done
    while read -r f; do
        [ -z "$f" ] && continue
        warn "Risky web file: $f"; ask "Delete $f?" y </dev/tty && { bk "$f"; rm -f "$f"; }
    done < <(find /var/www -type f \( -name 'phpinfo.php' -o -name 'info.php' -o -name 'shell*.php' -o -name 'c99*.php' -o -name 'r57*.php' -o -name 'adminer*.php' -o -name '*.bak' -o -name '*.old' -o -name '*.swp' -o -name '*~' \) 2>/dev/null)
    find /var/www -type d -name '.git' 2>/dev/null | while read -r g; do warn "Exposed git repo: $g"; done
    chown -R root:www-data /var/www 2>/dev/null; find /var/www -type d -exec chmod 755 {} + 2>/dev/null; find /var/www -type f -exec chmod 644 {} + 2>/dev/null
    find /var/www -type d -iname '*upload*' -exec chown -R www-data:www-data {} + 2>/dev/null
    log "Web root ownership root:www-data, dirs 755, files 644, upload dirs writable by www-data"
}

m_services() {
    hdr "Critical service hardening"
    is_critical ssh && pkg_installed openssh-server && harden_ssh
    is_critical ftp && { harden_vsftpd; harden_pureftpd_proftpd; }
    is_critical apache && { web_shells; harden_apache; }
    is_critical nginx && { web_shells; harden_nginx; }
    { is_critical php || is_critical apache || is_critical nginx; } && ls /etc/php/*/ >/dev/null 2>&1 && harden_php
    is_critical mysql && harden_mysql
    is_critical postgresql && harden_postgres
    is_critical samba && harden_samba
    is_critical postfix && harden_postfix
    is_critical bind9 && harden_bind
    is_critical squid && harden_squid
    if pkg_installed openssh-server && ! is_critical ssh; then
        ask "SSH is not critical. Remove openssh-server?" y && { systemctl disable --now ssh >/dev/null 2>&1; apt-get purge -y -q openssh-server >/dev/null 2>&1; log "openssh-server removed"; } || harden_ssh
    fi
    if ! is_critical ssh; then systemctl disable --now ssh.socket >/dev/null 2>&1; systemctl mask ssh.socket >/dev/null 2>&1; fi
    hdr "Unneeded services"
    local map="apache:apache2 nginx:nginx lighttpd:lighttpd ftp:vsftpd ftp:pure-ftpd ftp:proftpd-basic ftp:proftpd-core tftp:tftpd-hpa tftp:atftpd telnet:telnetd telnet:inetutils-telnetd rsh:rsh-server rsh:rsh-redone-server xinetd:xinetd inetd:openbsd-inetd inetd:inetutils-inetd samba:samba nfs:nfs-kernel-server nfs:rpcbind bind9:bind9 postfix:postfix sendmail:sendmail sendmail:sendmail-bin exim:exim4 exim:exim4-daemon-light dovecot:dovecot-core dovecot:dovecot-imapd dovecot:dovecot-pop3d snmp:snmpd squid:squid vnc:x11vnc vnc:tightvncserver vnc:tigervnc-standalone-server vnc:vino xrdp:xrdp mysql:mysql-server mysql:mariadb-server postgresql:postgresql cups:cups cups:cups-browsed avahi:avahi-daemon nis:nis nis:ypserv ldap:slapd dhcp:isc-dhcp-server dhcp:kea-dhcp4-server rsync:rsync talk:talkd talk:ntalk finger:fingerd x2go:x2goserver docker:docker.io docker:docker-ce apache:apache2-bin memcached:memcached redis:redis-server mongodb:mongodb-server nodejs:nodejs-unused openvpn:openvpn wireguard:wireguard-unused irc:ircd-hybrid irc:inspircd ngircd:ngircd minetest:minetest-server icecast:icecast2 openarena:openarena-server"
    local pair key pkg
    for pair in $map; do
        key="${pair%%:*}"; pkg="${pair#*:}"
        pkg_installed "$pkg" || continue
        is_critical "$key" && continue
        in_list "$pkg" "$AUTHORIZED_PKGS" && continue
        if [ "$key" = "rsync" ] || [ "$key" = "cups" ] || [ "$key" = "avahi" ]; then
            ask "$pkg is installed and not critical. Disable its service (keep package)? Your Mint round did not score avahi, cups or cups-browsed" n && { systemctl disable --now "$pkg" >/dev/null 2>&1; systemctl mask "$pkg" >/dev/null 2>&1; log "Disabled $pkg"; }
            continue
        fi
        ask "$pkg is installed and not in the critical list. Stop and purge it?" y && { systemctl disable --now "$pkg" >/dev/null 2>&1; DEBIAN_FRONTEND=noninteractive apt-get purge -y -q "$pkg" >/dev/null 2>&1 && log "Purged $pkg"; }
    done
    local svc
    for svc in $(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' | sed 's/\.service$//'); do
        case "$svc" in
            *apache*|*nginx*|*vsftpd*|*smbd*|*nmbd*|*named*|*postfix*|*dovecot*|*snmpd*|*squid*|*vnc*|*xrdp*|*mysql*|*mariadb*|*postgresql*|*telnet*|*tftp*|*rpcbind*|*nfs*|*inetd*|*cups*|*avahi*|*minetest*|*irc*)
                local k; k="$(echo "$svc" | sed -E 's/(apache2|nginx|vsftpd|smbd|nmbd|named|postfix|dovecot|snmpd|squid|xrdp|mysql|mariadb|postgresql).*/\1/')"
                case "$k" in smbd|nmbd) k=samba;; named) k=bind9;; mariadb) k=mysql;; apache2) k=apache;; vsftpd) k=ftp;; esac
                is_critical "$k" || warn "Still running and not critical: $svc"
                ;;
        esac
    done
    apt-get autoremove -y -q >/dev/null 2>&1
}

m_software() {
    hdr "Prohibited software"
    local p found=""
    for p in $(bad_pkgs); do
        pkg_installed "$p" || continue
        in_list "$p" "$AUTHORIZED_PKGS" && continue
        found="$found $p"
    done
    if [ -n "$found" ]; then
        echo "Installed and not authorized:$found"
        for p in $found; do
            ask "Purge $p?" y && { DEBIAN_FRONTEND=noninteractive apt-get purge -y -q "$p" >/dev/null 2>&1 && log "Purged $p" || err "Could not purge $p"; }
        done
        apt-get autoremove -y -q >/dev/null 2>&1
    else
        log "No listed prohibited packages installed"
    fi
    dpkg -l | awk '/^ii/{print $2}' | grep -iE 'crack|hack|sniff|scan|exploit|brute|keylog|rootkit|backdoor|torrent|steal|spy|poker|casino|game' | grep -vE '^(libc|libpam-cracklib|cracklib|libcrack|python3-scanf|sane|libsane|simple-scan|xsane|gnome-games-app)' | while read -r q; do in_list "$q" "$AUTHORIZED_PKGS" || warn "Suspicious package name: $q"; done
    if command -v snap >/dev/null; then
        snap list 2>/dev/null | awk 'NR>1{print $1}' | grep -vE '^(core[0-9]*|snapd|bare|gtk-common-themes|gnome-[0-9-]+|firefox|snap-store|snapd-desktop-integration|firmware-updater|thunderbird|mesa-.*|gnome-42-2204|gnome-46-2404|kf5-.*|cups)$' | while read -r s; do in_list "$s" "$AUTHORIZED_PKGS" || { warn "Snap: $s"; ask "Remove snap $s?" y && snap remove "$s" >/dev/null 2>&1 && log "Removed snap $s"; }; done
    fi
    if command -v flatpak >/dev/null; then
        flatpak list --app --columns=application 2>/dev/null | while read -r a; do [ -z "$a" ] && continue; in_list "$a" "$AUTHORIZED_PKGS" && continue; warn "Flatpak app: $a"; ask "Uninstall flatpak $a?" n && flatpak uninstall -y "$a" >/dev/null 2>&1 && log "Removed $a"; done
    fi
    for d in /opt /usr/local/bin /usr/local/sbin /usr/games /usr/local/games /usr/share/games /srv; do
        [ -d "$d" ] || continue
        find "$d" -maxdepth 2 -mindepth 1 ! -path '/opt/CyberPatriot*' 2>/dev/null | while read -r x; do warn "Review: $x"; done
    done
    for t in john hydra nmap nc.traditional ncat netcat socat ophcrack hashcat medusa aircrack-ng nikto sqlmap msfconsole ettercap wireshark tshark crackmapexec responder; do
        command -v "$t" >/dev/null 2>&1 && { local tp; tp="$(command -v "$t")"; dpkg -S "$tp" >/dev/null 2>&1 || warn "Tool not from a package: $tp"; }
    done
}

m_media() {
    hdr "Media files, archives and plaintext secrets"
    local list; list="$(media_find)"
    if [ -z "$list" ]; then log "No media/archive files found"; else
        echo "$list" > "$WORK/media_$STAMP.txt"
        echo "$list" | sed 's/^/    /'
        echo "List saved to $WORK/media_$STAMP.txt"
        if ask "Review and delete each file one by one?" y; then
            local f
            while read -r f; do
                [ -z "$f" ] && continue
                ask "Delete $f ?" y </dev/tty && { mkdir -p "$BACKUP/media"; rm -f "$f"; log "Deleted $f"; }
            done < "$WORK/media_$STAMP.txt"
        fi
    fi
    local pw
    pw="$(grep -rliE 'password|passwd|pwd\s*=|credentials|ssn|social security|credit card|DL-[A-Z0-9]{6,}' /home /root /srv /opt /var/www /tmp --include='*.txt' --include='*.csv' --include='*.xlsx' --include='*.ods' --include='*.doc*' --include='*.odt' --include='*.json' --include='*.conf' --include='*.bak' 2>/dev/null | grep -v '/\.mozilla/\|/\.cache/')"
    [ -n "$pw" ] && { warn "Files that may hold plaintext secrets (forensics first, then decide):"; echo "$pw" | sed 's/^/    /'; }
    for h in /root /home/*; do
        [ -f "$h/.bash_history" ] && grep -qiE 'passw|nc -l|ncat|/dev/tcp|chmod \+s|useradd|visudo' "$h/.bash_history" && warn "Interesting commands in $h/.bash_history"
    done
}

m_backdoors() {
    hdr "Backdoors and persistence"
    echo "Listening sockets:"; ss -tulpn | sed 's/^/    /'
    local known="sshd|systemd-resolve|cupsd|avahi-daemon|vsftpd|apache2|nginx|mysqld|mariadbd|postgres|smbd|nmbd|master|dovecot|named|squid|chronyd|ntpd|dhclient|NetworkManager|systemd|rpcbind|xrdp|x2goserver|exim4|php-fpm|snmpd|containerd|dockerd|cups-browsed|rsyslogd"
    ss -tulpnH 2>/dev/null | while read -r line; do
        local proc pid
        proc="$(echo "$line" | grep -oP 'users:\(\("\K[^"]+')"
        pid="$(echo "$line" | grep -oP 'pid=\K[0-9]+' | head -1)"
        [ -z "$pid" ] && continue
        local exe cmd
        exe="$(readlink -f /proc/"$pid"/exe 2>/dev/null)"
        cmd="$(tr '\0' ' ' < /proc/"$pid"/cmdline 2>/dev/null)"
        if ! echo "$proc" | grep -qE "^($known)$" || echo "$exe" | grep -qE '/(perl|python[0-9.]*|nc|ncat|netcat|nc\.traditional|socat|bash|sh|ruby|php|node)$'; then
            warn "Suspicious listener: $proc pid=$pid exe=$exe cmd=$cmd"
            echo "    $line"
            ask "Kill pid $pid ($proc)? (answer its forensics question first)" n && { kill -9 "$pid"; log "Killed $pid"; }
        fi
    done
    echo "Cron entries:"
    cat /etc/crontab 2>/dev/null | grep -vE '^\s*(#|$)' | sed 's/^/    /'
    for f in /etc/cron.d/* /etc/cron.hourly/* /etc/cron.daily/* /etc/cron.weekly/* /etc/cron.monthly/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in 0anacron|apt-compat|dpkg|logrotate|man-db|mlocate|plocate|popularity-contest|e2scrub_all|anacron|sysstat|php|.placeholder|apache2|bsdmainutils|cracklib-runtime|passwd|update-notifier-common|exim4-base|spamassassin|ntp|chkrootkit|rkhunter|clamav-freshclam|apt-show-versions|debtags|google-chrome|chromium|mintupdate|mdadm|certbot|sendmail|samba|quota|aptitude|ubuntu-advantage-tools|fstrim|0hourly|apport|logwatch|lynis|unattended-upgrades) continue;; esac
        warn "Unusual cron file: $f"; sed 's/^/        /' "$f" | head -10
        ask "Delete $f?" n && { bk "$f"; rm -f "$f"; log "Deleted $f"; }
    done
    for u in $(cut -d: -f1 /etc/passwd); do
        local ct; ct="$(crontab -l -u "$u" 2>/dev/null | grep -vE '^\s*(#|$)')"
        [ -z "$ct" ] && continue
        warn "crontab for $u:"; echo "$ct" | sed 's/^/        /'
        ask "Remove the crontab for $u?" n && { crontab -l -u "$u" > "$BACKUP/crontab_$u" 2>/dev/null; crontab -r -u "$u"; log "Removed crontab $u"; }
    done
    atq 2>/dev/null | while read -r j _; do warn "at job $j"; ask "Remove at job $j?" y && atrm "$j"; done
    for f in /etc/rc.local /etc/rc.d/rc.local; do
        [ -f "$f" ] || continue
        local body; body="$(grep -vE '^\s*(#|$|exit 0)' "$f")"
        [ -n "$body" ] && { warn "$f runs:"; echo "$body" | sed 's/^/        /'; ask "Reset $f to empty?" n && { bk "$f"; printf '#!/bin/sh -e\nexit 0\n' > "$f"; log "Reset $f"; }; }
    done
    [ -s /etc/ld.so.preload ] && { err "/etc/ld.so.preload exists:"; cat /etc/ld.so.preload; ask "Remove /etc/ld.so.preload?" y && { bk /etc/ld.so.preload; rm -f /etc/ld.so.preload; log "Removed ld.so.preload"; }; }
    for unit in /etc/systemd/system/*.service /etc/systemd/system/*.timer /etc/systemd/system/*/*.service /usr/lib/systemd/system/*.service /lib/systemd/system/*.service; do
        [ -f "$unit" ] || continue
        [ -L "$unit" ] && continue
        local ex; ex="$(grep -E '^\s*Exec(Start|StartPre|StartPost)=' "$unit" 2>/dev/null)"
        if echo "$ex" | grep -qE '/(tmp|var/tmp|dev/shm|home|root|opt|usr/share|usr/games)/|nc |ncat|netcat|socat|/dev/tcp|perl -e|python[0-9.]* -c|bash -i|base64'; then
            warn "Suspicious unit: $unit"; echo "$ex" | sed 's/^/        /'
            ask "Disable and delete $unit?" n && { local n; n="$(basename "$unit")"; systemctl disable --now "$n" >/dev/null 2>&1; bk "$unit"; rm -f "$unit"; systemctl daemon-reload; log "Removed $unit"; }
        fi
    done
    for f in /etc/profile /etc/profile.d/*.sh /etc/bash.bashrc /etc/environment /root/.bashrc /root/.profile /root/.bash_profile /home/*/.bashrc /home/*/.profile /home/*/.bash_profile /home/*/.bash_logout /home/*/.zshrc; do
        [ -f "$f" ] || continue
        if grep -nE "alias (sudo|ls|cd|su|passwd|cat|apt|apt-get)=|/dev/tcp|nc -e|ncat|socat|curl .*\| *(ba)?sh|wget .*\| *(ba)?sh|LD_PRELOAD|PROMPT_COMMAND=.*(curl|nc|wget)" "$f" >/dev/null; then
            warn "Suspicious line in $f:"; grep -nE "alias (sudo|ls|cd|su|passwd|cat|apt|apt-get)=|/dev/tcp|nc -e|ncat|socat|curl .*\| *(ba)?sh|wget .*\| *(ba)?sh|LD_PRELOAD|PROMPT_COMMAND" "$f" | sed 's/^/        /'
            ask "Comment out those lines in $f?" y && { bk "$f"; sed -i -E "s/^(.*(alias (sudo|ls|cd|su|passwd|cat|apt|apt-get)=|\/dev\/tcp|nc -e|ncat|socat|curl .*\| *(ba)?sh|wget .*\| *(ba)?sh|LD_PRELOAD).*)$/#\1/" "$f"; log "Neutralized $f"; }
        fi
    done
    for d in /etc/xdg/autostart /home/*/.config/autostart /root/.config/autostart; do
        [ -d "$d" ] || continue
        for f in "$d"/*.desktop; do
            [ -f "$f" ] || continue
            local ex2; ex2="$(grep -E '^Exec=' "$f")"
            echo "$ex2" | grep -qE '/(tmp|home|opt|usr/share|dev/shm)/|nc |ncat|socat|python|perl|bash -c' && { warn "Autostart: $f -> $ex2"; ask "Delete $f?" y && { bk "$f"; rm -f "$f"; }; }
        done
    done
    local hits
    hits="$(grep -rlIE 'IO::Socket|socket\.socket\(|fsockopen|\$0 *= *"|/bin/(ba)?sh -i|pty\.spawn|nc(at)? -[a-z]*e |bash -c .*/dev/tcp' /usr/local /opt /etc /var /srv /home /root /usr/share /usr/games /usr/lib/cgi-bin /tmp /dev/shm 2>/dev/null | grep -vE '^/(usr/share/(perl|perl5|doc|man|python|lintian|vim|emacs|zsh|bash-completion|gtk-doc|javascript)|var/lib/(dpkg|apt)|usr/share/[a-z]*-?doc)/' | grep -vE '\.(pm|pyc|html|htm|gz|md)$' | head -50)"
    if [ -n "$hits" ]; then
        warn "Scripts with socket or shell code (possible backdoors):"
        local f
        for f in $hits; do
            dpkg -S "$f" >/dev/null 2>&1 && continue
            echo "    $f"
            ask "Delete $f (answer its forensics question first)?" n && { bk "$f"; pkill -f "$f" 2>/dev/null; rm -f "$f"; log "Deleted $f"; }
        done
    fi
    for f in /bin/nc.traditional /usr/bin/nc.traditional; do [ -e "$f" ] && warn "$f present (remove netcat-traditional unless authorized)"; done
    if ask "Install and run debsums to find altered system binaries (slow)?" n; then
        apt-get install -y -q debsums >/dev/null 2>&1 && debsums -s 2>&1 | sed 's/^/    /'
    fi
    bk /etc/hosts
    grep -vE '^\s*(#|$)|^\s*(127\.0\.[01]\.1|::1|ff02::|fe00::)' /etc/hosts | while read -r l; do warn "hosts entry: $l"; done
    ask "Reset /etc/hosts to the default (localhost and hostname only)?" n && printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n::1\tlocalhost ip6-localhost ip6-loopback\nff02::1\tip6-allnodes\nff02::2\tip6-allrouters\n' "$(hostname)" > /etc/hosts && log "hosts reset"
    grep -vE '^\s*(#|$)' /etc/hosts.allow 2>/dev/null | while read -r l; do warn "hosts.allow: $l"; done
    grep -qE '^\s*nameserver' /etc/resolv.conf || warn "No nameserver in resolv.conf"
}

m_updates() {
    hdr "Package sources and updates"
    bk /etc/apt
    local f
    for f in /etc/apt/apt.conf.d/*; do
        grep -qiE 'Acquire::(http|https|ftp)::Proxy|APT::Periodic::(Update-Package-Lists|Unattended-Upgrade)\s+"0"|AllowUnauthenticated|AllowInsecureRepositories|AllowDowngradeToInsecureRepositories|Verify-Peer\s+"false"' "$f" 2>/dev/null || continue
        warn "Suspicious APT setting in $f:"; grep -nE 'Proxy|Periodic|AllowUnauth|AllowInsecure|Verify-Peer' "$f" | sed 's/^/        /'
        ask "Remove those lines from $f?" y && sed -i -E '/Acquire::(http|https|ftp)::Proxy|AllowUnauthenticated|AllowInsecureRepositories|AllowDowngradeToInsecureRepositories|Verify-Peer/d' "$f"
    done
    grep -rlE 'trusted=yes|\[trusted' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | while read -r t; do warn "trusted=yes repo in $t"; sed -i -E 's/\s*trusted=yes//; s/\[\s*\]//' "$t"; done
    if [ "$DISTRO" = "linuxmint" ]; then
        local off=/etc/apt/sources.list.d/official-package-repositories.list
        if [ -n "$UBU_CODENAME" ] && ask "Rewrite Mint official repo file for $CODENAME/$UBU_CODENAME (fixes corrupt sources)?" y; then
            cat > "$off" <<EOF
deb http://packages.linuxmint.com $CODENAME main upstream import backport

deb http://archive.ubuntu.com/ubuntu $UBU_CODENAME main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $UBU_CODENAME-updates main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $UBU_CODENAME-backports main restricted universe multiverse

deb http://security.ubuntu.com/ubuntu/ $UBU_CODENAME-security main restricted universe multiverse
EOF
            log "Mint official repos restored"
        fi
        [ -f /etc/apt/sources.list ] && grep -qvE '^\s*(#|$)' /etc/apt/sources.list && { warn "/etc/apt/sources.list has entries on Mint (should be empty):"; grep -vE '^\s*(#|$)' /etc/apt/sources.list | sed 's/^/        /'; ask "Comment them out?" y && sed -i -E 's/^([^#].*)/#\1/' /etc/apt/sources.list; }
    elif [ "$DISTRO" = "debian" ]; then
        if [ -n "$CODENAME" ] && ask "Rewrite /etc/apt/sources.list for Debian $CODENAME (main, security, updates)?" y; then
            local comp="main contrib non-free-firmware"
            [ "$CODENAME" = "bullseye" ] && comp="main contrib non-free"
            cat > /etc/apt/sources.list <<EOF
deb http://deb.debian.org/debian $CODENAME $comp
deb http://deb.debian.org/debian $CODENAME-updates $comp
deb http://security.debian.org/debian-security $CODENAME-security $comp
EOF
            [ -f /etc/apt/sources.list.d/debian.sources ] && mv /etc/apt/sources.list.d/debian.sources "$BACKUP/debian.sources.moved"
            log "Debian sources restored"
        fi
    elif [ "$DISTRO" = "ubuntu" ]; then
        local uc="${UBU_CODENAME:-$CODENAME}"
        if [ -n "$uc" ] && ask "Rewrite Ubuntu sources for $uc (main, updates, backports, security)?" y; then
            if [ -f /etc/apt/sources.list.d/ubuntu.sources ] || [ "$uc" = "noble" ] || [ "$uc" = "oracular" ] || [ "$uc" = "plucky" ] || [ "$uc" = "questing" ]; then
                cat > /etc/apt/sources.list.d/ubuntu.sources <<EOF
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: $uc $uc-updates $uc-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu/
Suites: $uc-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
                [ -f /etc/apt/sources.list ] && sed -i -E 's/^([^#].*)/#\1/' /etc/apt/sources.list
            else
                cat > /etc/apt/sources.list <<EOF
deb http://archive.ubuntu.com/ubuntu $uc main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $uc-updates main restricted universe multiverse
deb http://archive.ubuntu.com/ubuntu $uc-backports main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu $uc-security main restricted universe multiverse
EOF
            fi
            log "Ubuntu sources restored"
        fi
    fi
    for f in /etc/apt/sources.list.d/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in official-package-repositories.list|debian.sources|ubuntu.sources|google-chrome.list|mozillateam-ubuntu-ppa-*|*.save) continue;; esac
        warn "Extra repo file $f:"; grep -vE '^\s*(#|$)' "$f" | sed 's/^/        /'
        ask "Disable $f (keep it if the README needs this software)?" n && { mv "$f" "$BACKUP/$(basename "$f").disabled"; log "Disabled $f"; }
    done
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        [ -f "$f" ] && grep -qE '^\s*deb(-src)?\s+(\[[^]]*\]\s+)?cdrom:' "$f" && { sed -i -E 's/^(\s*deb(-src)?\s+(\[[^]]*\]\s+)?cdrom:.*)/#\1/' "$f"; log "Commented out the cdrom source in $f"; }
    done
    grep -rhoE '(https?|ftp)://[^/ ]+' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | sort -u | grep -vE '(linuxmint\.com|ubuntu\.com|(deb|security|ftp[^.]*)\.debian\.org|mozilla\.(org|net)|google\.com|launchpadcontent\.net|ppa\.launchpad\.net|mirrors?\.|archive\.)' | while read -r h; do warn "Unofficial repository host: $h"; done
    for p in /etc/apt/preferences /etc/apt/preferences.d/*; do
        [ -f "$p" ] || continue
        grep -qE 'Pin-Priority:\s*-' "$p" && { warn "APT pin blocks packages in $p:"; cat "$p" | sed 's/^/        /'; ask "Remove $p?" y && rm -f "$p"; }
    done
    dpkg --get-selections | awk '$2=="hold"{print $1}' | while read -r h; do warn "Package on hold: $h"; ask "Unhold $h?" y && apt-mark unhold "$h" >/dev/null; done
    apt-get install -y -q unattended-upgrades apt-listchanges >/dev/null 2>&1
    cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF
    cp /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/10periodic
    systemctl enable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
    local uu=/etc/apt/apt.conf.d/50unattended-upgrades
    if [ -f "$uu" ]; then
        sed -i -E 's#^(\s*)//\s*("\$\{distro_id\}:\$\{distro_codename\}-security";)#\1\2#; s#^(\s*)//\s*("\$\{distro_id\}ESMApps:\$\{distro_codename\}-apps-security";)#\1\2#; s#^(\s*)//\s*("\$\{distro_id\}ESM:\$\{distro_codename\}-infra-security";)#\1\2#; s#^(\s*)//\s*("origin=Debian,codename=\$\{distro_codename\}-security,label=Debian-Security";)#\1\2#; s#^(\s*)//\s*("origin=Debian,codename=\$\{distro_codename\},label=Debian-Security";)#\1\2#; s#^(\s*)//\s*("origin=Debian,codename=\$\{distro_codename\}-updates";)#\1\2#' "$uu"
        grep -E 'security' "$uu" | grep -vE '^\s*//' | head -3 | sed 's/^/    origin: /'
        log "Security origins enabled in 50unattended-upgrades"
    fi
    log "Automatic updates on (20auto-upgrades, 10periodic)"
    if [ "$DISTRO" = "linuxmint" ] && command -v mintupdate-automation >/dev/null; then
        mintupdate-automation upgrade enable >/dev/null 2>&1 && log "Mint Update Manager automation: upgrades enabled"
        mintupdate-automation autoremove enable >/dev/null 2>&1 && log "Mint automation: autoremove enabled"
        local su; su="$SELF_USER"
        [ -n "$su" ] && sudo -u "$su" dbus-launch gsettings set com.linuxmint.updates refresh-schedule-enabled true >/dev/null 2>&1
        [ -n "$su" ] && sudo -u "$su" dbus-launch gsettings set com.linuxmint.updates auto-refresh-days 1 >/dev/null 2>&1
        [ -n "$su" ] && sudo -u "$su" dbus-launch gsettings set com.linuxmint.updates refresh-days 1 >/dev/null 2>&1
        [ -n "$su" ] && sudo -u "$su" dbus-launch gsettings reset com.linuxmint.updates blacklist >/dev/null 2>&1 && log "Mint Update Manager ignore list cleared"
        warn "Also open Update Manager > Edit > Preferences > Automation and confirm each switch, and check Preferences > Packages for blocked updates"
    fi
    if ask "Run apt update and full-upgrade now (takes time; run it early)?" y; then
        dpkg --configure -a >/dev/null 2>&1
        apt-get update 2>&1 | tail -3
        DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" full-upgrade 2>&1 | tail -5
        log "System upgraded"
    fi
    for p in bash sudo openssh-server openssh-client openssl libssl3 libssl3t64 firefox firefox-esr thunderbird chromium google-chrome-stable libreoffice libreoffice-core gimp vlc filezilla git python3 perl gnupg ca-certificates tzdata php8.1 php8.2 php8.3 php-fpm nodejs vsftpd apache2 nginx mysql-server mariadb-server php samba postfix x2goserver linux-image-generic linux-generic linux-image-amd64 glibc-source libc6 systemd polkitd policykit-1 xz-utils openssl curl wget; do
        pkg_installed "$p" && apt-get install -y -q --only-upgrade "$p" >/dev/null 2>&1
    done
    command -v snap >/dev/null && snap refresh >/dev/null 2>&1
    command -v flatpak >/dev/null && flatpak update -y >/dev/null 2>&1
    log "Key packages, snaps and flatpaks updated"
}

m_display() {
    hdr "Login screen, guest and GUI settings"
    mkdir -p /etc/lightdm
    if [ -d /etc/lightdm ] && { pkg_installed lightdm || [ -f /etc/lightdm/lightdm.conf ]; }; then
        bk /etc/lightdm /usr/share/lightdm/lightdm.conf.d
        set_ini /etc/lightdm/lightdm.conf "Seat:*" allow-guest false
        set_ini /etc/lightdm/lightdm.conf "Seat:*" greeter-hide-users true
        set_ini /etc/lightdm/lightdm.conf "Seat:*" greeter-show-manual-login true
        set_ini /etc/lightdm/lightdm.conf "Seat:*" greeter-allow-guest false
        set_ini /etc/lightdm/lightdm.conf "Seat:*" xserver-allow-tcp false
        for f in /etc/lightdm/lightdm.conf.d/*.conf /usr/share/lightdm/lightdm.conf.d/*.conf /etc/lightdm/lightdm-gtk-greeter.conf; do
            [ -f "$f" ] && sed -i -E 's/^(\s*(greeter-)?allow-guest\s*=\s*)true/\1false/' "$f"
        done
        if [ -f /etc/lightdm/slick-greeter.conf ] || pkg_installed slick-greeter; then set_ini /etc/lightdm/slick-greeter.conf Greeter draw-user-backgrounds false; fi
        grep -E '^\s*autologin-user\s*=' /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d/*.conf 2>/dev/null | grep -v "=$SELF_USER\$" | while read -r l; do warn "Autologin for another user: $l"; done
        log "LightDM: guest off, users hidden, manual login on"
    fi
    if [ -f /etc/gdm3/custom.conf ] || pkg_installed gdm3; then
        bk /etc/gdm3
        mkdir -p /etc/gdm3
        set_ini /etc/gdm3/custom.conf security DisallowTCP true
        set_ini /etc/gdm3/custom.conf xdmcp Enable false
        local ga; ga="$(grep -E '^\s*AutomaticLogin\s*=' /etc/gdm3/custom.conf | cut -d= -f2 | tr -d ' ')"
        [ -n "$ga" ] && [ "$ga" != "$SELF_USER" ] && { warn "GDM autologin for $ga"; ask "Turn off GDM automatic login for $ga?" y && set_ini /etc/gdm3/custom.conf daemon AutomaticLoginEnable false; }
        set_ini /etc/gdm3/custom.conf daemon TimedLoginEnable false
        local g=/etc/gdm3/greeter.dconf-defaults
        [ -f "$g" ] && { set_ini "$g" org/gnome/login-screen disable-user-list true; set_ini "$g" org/gnome/login-screen disable-restart-buttons true; }
        mkdir -p /etc/dconf/profile /etc/dconf/db/gdm.d
        printf 'user-db:user\nsystem-db:gdm\nfile-db:/usr/share/gdm/greeter-dconf-defaults\n' > /etc/dconf/profile/gdm
        printf '[org/gnome/login-screen]\ndisable-user-list=true\nbanner-message-enable=true\nbanner-message-text='"'"'Authorized users only'"'"'\n' > /etc/dconf/db/gdm.d/00-login-screen
        dconf update 2>/dev/null
        log "GDM3: user list hidden, TCP and XDMCP off"
    fi
    mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
    [ -f /etc/dconf/profile/user ] || printf 'user-db:user\nsystem-db:local\n' > /etc/dconf/profile/user
    cat > /etc/dconf/db/local.d/00-cyberpatriot <<'EOF'
[org/gnome/desktop/screensaver]
lock-enabled=true
lock-delay=uint32 0
idle-activation-enabled=true

[org/gnome/desktop/session]
idle-delay=uint32 300

[org/gnome/desktop/media-handling]
automount=false
automount-open=false
autorun-never=true

[org/cinnamon/desktop/screensaver]
lock-enabled=true
lock-delay=uint32 0

[org/cinnamon/desktop/session]
idle-delay=uint32 300

[org/cinnamon/desktop/media-handling]
automount=false
automount-open=false
autorun-never=true
EOF
    mkdir -p /etc/dconf/db/local.d/locks
    cat > /etc/dconf/db/local.d/locks/00-cyberpatriot <<'EOF'
/org/gnome/desktop/screensaver/lock-enabled
/org/gnome/desktop/screensaver/lock-delay
/org/gnome/desktop/session/idle-delay
/org/gnome/desktop/media-handling/automount
/org/gnome/desktop/media-handling/automount-open
/org/gnome/desktop/media-handling/autorun-never
/org/cinnamon/desktop/screensaver/lock-enabled
/org/cinnamon/desktop/screensaver/lock-delay
/org/cinnamon/desktop/session/idle-delay
/org/cinnamon/desktop/media-handling/automount
/org/cinnamon/desktop/media-handling/automount-open
/org/cinnamon/desktop/media-handling/autorun-never
EOF
    dconf update 2>/dev/null && log "Screen lock after 5 minutes, autorun off (dconf, locked so user settings can't override)"
    local su2
    for su2 in $(human_users); do
        sudo -u "$su2" dbus-launch gsettings set org.cinnamon.desktop.screensaver lock-enabled true >/dev/null 2>&1
        sudo -u "$su2" dbus-launch gsettings set org.gnome.desktop.screensaver lock-enabled true >/dev/null 2>&1
    done
    printf 'Authorized users only. All activity may be monitored and reported.\n' > /etc/issue.net
    printf 'Authorized users only. All activity may be monitored and reported.\n' > /etc/issue
    log "Login banners set"
}

m_audit_logging() {
    hdr "Auditing, logging and AppArmor"
    apt-get install -y -q auditd audispd-plugins >/dev/null 2>&1 || apt-get install -y -q auditd >/dev/null 2>&1
    if command -v auditctl >/dev/null; then
        mkdir -p /etc/audit/rules.d
        cat > /etc/audit/rules.d/99-cyberpatriot.rules <<'EOF'
-D
-b 8192
-f 1
-w /etc/passwd -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/gshadow -p wa -k identity
-w /etc/security/opasswd -p wa -k identity
-w /etc/sudoers -p wa -k scope
-w /etc/sudoers.d/ -p wa -k scope
-w /var/log/sudo.log -p wa -k actions
-w /etc/ssh/sshd_config -p wa -k sshd
-w /etc/pam.d/ -p wa -k pam
-w /etc/login.defs -p wa -k login
-w /var/log/faillog -p wa -k logins
-w /var/log/lastlog -p wa -k logins
-w /var/run/faillock/ -p wa -k logins
-w /etc/crontab -p wa -k cron
-w /etc/cron.d/ -p wa -k cron
-w /var/spool/cron/ -p wa -k cron
-w /etc/hosts -p wa -k network
-w /etc/systemd/system/ -p wa -k systemd
-w /sbin/insmod -p x -k modules
-w /sbin/rmmod -p x -k modules
-w /sbin/modprobe -p x -k modules
-a always,exit -F arch=b64 -S execve -C uid!=euid -F euid=0 -k setuid
-a always,exit -F arch=b64 -S sethostname,setdomainname -k system-locale
-a always,exit -F arch=b64 -S chmod,fchmod,fchmodat -F auid>=1000 -F auid!=4294967295 -k perm_mod
-a always,exit -F arch=b64 -S unlink,unlinkat,rename,renameat -F auid>=1000 -F auid!=4294967295 -k delete
EOF
        augenrules --load >/dev/null 2>&1
        systemctl enable --now auditd >/dev/null 2>&1
        set_eq_kv /etc/audit/auditd.conf max_log_file 50 " = "
        set_eq_kv /etc/audit/auditd.conf max_log_file_action keep_logs " = "
        log "auditd enabled with rules"
    fi
    apt-get install -y -q rsyslog >/dev/null 2>&1; systemctl enable --now rsyslog >/dev/null 2>&1
    mkdir -p /etc/systemd/journald.conf.d; printf '[Journal]\nStorage=persistent\nCompress=yes\n' > /etc/systemd/journald.conf.d/cp.conf; systemctl restart systemd-journald 2>/dev/null
    systemctl enable --now apparmor >/dev/null 2>&1
    apt-get install -y -q apparmor-utils apparmor-profiles >/dev/null 2>&1
    command -v aa-enforce >/dev/null && ask "Put AppArmor profiles in /etc/apparmor.d into enforce mode?" n && aa-enforce /etc/apparmor.d/* >/dev/null 2>&1
    aa-status 2>/dev/null | head -3 | sed 's/^/    /'
    if ! grep -q 'apparmor=1' /etc/default/grub 2>/dev/null && [ -f /etc/default/grub ]; then
        ask "Add apparmor=1 security=apparmor audit=1 to GRUB (applies after reboot)?" n && { bk /etc/default/grub; sed -i -E 's/^(GRUB_CMDLINE_LINUX=")/\1apparmor=1 security=apparmor audit=1 /' /etc/default/grub; update-grub >/dev/null 2>&1; }
    fi
    systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || systemctl enable --now chrony >/dev/null 2>&1
    log "rsyslog, journald, AppArmor, time sync on (time zone untouched)"
    if ask "Install fail2ban for SSH (only if SSH is critical)?" n; then
        apt-get install -y -q fail2ban >/dev/null 2>&1 && printf '[sshd]\nenabled = true\nmaxretry = 5\nbantime = 1800\n' > /etc/fail2ban/jail.local && systemctl enable --now fail2ban >/dev/null 2>&1 && log "fail2ban on"
    fi
    if ask "Install and run rkhunter/chkrootkit and ClamAV scans (slow, use a spare terminal)?" n; then
        apt-get install -y -q rkhunter chkrootkit clamav >/dev/null 2>&1
        freshclam >/dev/null 2>&1
        chkrootkit -q 2>&1 | sed 's/^/    /' | head -40
        rkhunter --update >/dev/null 2>&1; rkhunter --check --sk --rwo 2>&1 | sed 's/^/    /' | head -40
        clamscan -r -i /home /tmp /var/tmp /opt /srv /var/www /usr/local /root 2>/dev/null | sed 's/^/    /'
    fi
}

m_browser() {
    hdr "Browser policies"
    local pol
    for d in /usr/lib/firefox/distribution /usr/lib/firefox-esr/distribution /etc/firefox/policies; do
        [ -d "$(dirname "$d")" ] || continue
        mkdir -p "$d"; pol="$d/policies.json"; bk "$pol"
        cat > "$pol" <<'EOF'
{
  "policies": {
    "DisableTelemetry": true,
    "DisableFirefoxStudies": true,
    "BlockAboutConfig": false,
    "PopupBlocking": { "Default": true, "Locked": true },
    "EnableTrackingProtection": { "Value": true, "Locked": true, "Cryptomining": true, "Fingerprinting": true },
    "HttpsOnlyMode": "force_enabled",
    "DNSOverHTTPS": { "Enabled": true, "Locked": false },
    "PasswordManagerEnabled": false,
    "OfferToSaveLogins": false,
    "DisableFormHistory": true,
    "ExtensionSettings": { "*": { "installation_mode": "allowed" } },
    "Preferences": {
      "browser.safebrowsing.malware.enabled": { "Value": true, "Status": "locked" },
      "browser.safebrowsing.phishing.enabled": { "Value": true, "Status": "locked" },
      "browser.safebrowsing.downloads.enabled": { "Value": true, "Status": "locked" },
      "browser.safebrowsing.downloads.remote.block_dangerous": { "Value": true, "Status": "locked" },
      "browser.safebrowsing.downloads.remote.block_potentially_unwanted": { "Value": true, "Status": "locked" },
      "dom.disable_open_during_load": { "Value": true, "Status": "locked" },
      "xpinstall.whitelist.required": { "Value": true, "Status": "locked" }
    }
  }
}
EOF
        log "Firefox policy written to $pol"
    done
    for d in /etc/opt/chrome/policies/managed /etc/chromium/policies/managed /etc/chromium-browser/policies/managed; do
        local parent="${d%/policies/managed}"
        { [ -d "$parent" ] || pkg_installed chromium || pkg_installed google-chrome-stable; } || continue
        mkdir -p "$d"
        cat > "$d/cyberpatriot.json" <<'EOF'
{
  "SafeBrowsingProtectionLevel": 2,
  "DefaultPopupsSetting": 2,
  "PasswordManagerEnabled": false,
  "DownloadRestrictions": 1,
  "HttpsOnlyMode": "force_enabled",
  "BlockThirdPartyCookies": true,
  "SitePerProcess": true,
  "AlternateErrorPagesEnabled": false
}
EOF
        log "Chrome/Chromium policy written to $d"
    done
    warn "Set the README default browser: xdg-settings set default-web-browser <name>.desktop for each user, and update-alternatives --config x-www-browser"
}

m_misc() {
    hdr "Other settings"
    systemctl disable --now kdump >/dev/null 2>&1
    if [ -f /etc/default/apport ]; then set_eq_kv /etc/default/apport enabled 0; systemctl disable --now apport >/dev/null 2>&1; fi
    grep -qE '^\s*TMOUT' /etc/profile.d/*.sh 2>/dev/null || printf 'TMOUT=900\nreadonly TMOUT\nexport TMOUT\n' > /etc/profile.d/99-tmout.sh
    grep -qE '^umask 027' /etc/profile.d/99-umask.sh 2>/dev/null || echo "umask 027" > /etc/profile.d/99-umask.sh
    if [ -f /etc/default/grub ] && ! grep -q '^set superusers' /etc/grub.d/40_custom 2>/dev/null; then
        warn "GRUB has no password. Optional: grub-mkpasswd-pbkdf2, then add set superusers and password_pbkdf2 to /etc/grub.d/40_custom and run update-grub"
    fi
    if grep -qE '^\s*[^#].*\s/tmp\s' /etc/fstab; then :; else
        ask "Mount /dev/shm with noexec,nosuid,nodev?" y && { grep -q '/dev/shm' /etc/fstab || echo "tmpfs /dev/shm tmpfs defaults,noexec,nosuid,nodev 0 0" >> /etc/fstab; mount -o remount,noexec,nosuid,nodev /dev/shm 2>/dev/null; }
    fi
    if pkg_installed nfs-kernel-server && [ -f /etc/exports ]; then
        grep -nE 'no_root_squash|\*\(rw' /etc/exports && warn "/etc/exports has risky options"
        sed -i 's/no_root_squash/root_squash/g' /etc/exports; exportfs -ra 2>/dev/null
    fi
    if [ -f /etc/postfix/main.cf ] && ! is_critical postfix; then set_eq_kv /etc/postfix/main.cf inet_interfaces loopback-only " = "; fi
    log "Shell timeout 900s, umask 027"
}

m_verify() {
    hdr "Verification"
    echo "Users with UID>=1000: $(human_users | tr '\n' ' ')"
    echo "sudo group: $(getent group sudo | cut -d: -f4)"
    echo "Empty passwords: $(awk -F: '$2==""{print $1}' /etc/shadow | tr '\n' ' ')"
    echo "Root locked: $(passwd -S root 2>/dev/null | awk '{print $2}')"
    echo "UFW: $(ufw status | head -1)"
    echo "ASLR $(sysctl -n kernel.randomize_va_space) syncookies $(sysctl -n net.ipv4.tcp_syncookies) ip_forward $(sysctl -n net.ipv4.ip_forward) sysrq $(sysctl -n kernel.sysrq)"
    echo "pwquality/remember: $(grep -E 'pam_unix.so|pam_pwquality' /etc/pam.d/common-password | tr -s ' ' | tr '\n' '|')"
    echo "faillock in common-auth: $(grep -c pam_faillock /etc/pam.d/common-auth)"
    echo "nullok left: $(grep -c nullok /etc/pam.d/common-auth)"
    for s in $CRITICAL; do
        case "$s" in ssh) n=ssh;; ftp) n=vsftpd;; apache) n=apache2;; samba) n=smbd;; bind9) n=named;; *) n="$s";; esac
        printf 'Critical %-10s %s\n' "$s" "$(systemctl is-active "$n" 2>/dev/null)"
    done
    echo "Listening:"; ss -tulpn | sed 's/^/    /'
    echo "Log: $LOG   Report: $REPORT   Backups: $BACKUP"
}

m_deep() {
    hdr "Deep checks (CIS and STIG extras, hidden persistence)"
    bk /etc/login.defs /etc/default/useradd /etc/shells /etc/polkit-1 /etc/udev/rules.d /etc/sudo.conf /etc/ld.so.conf.d
    set_space_kv /etc/login.defs HOME_MODE 0750
    useradd -D -f 30 >/dev/null 2>&1 && log "New accounts lock 30 days after password expiry"
    local x u h f d g
    for x in $(cut -d: -f3 /etc/passwd | sort -n | uniq -d); do warn "Duplicate UID $x: $(awk -F: -v i="$x" '$3==i{print $1}' /etc/passwd | tr '\n' ' ')"; done
    for x in $(cut -d: -f1 /etc/passwd | sort | uniq -d); do warn "Duplicate user name $x"; done
    for x in $(cut -d: -f3 /etc/group | sort -n | uniq -d); do warn "Duplicate GID $x: $(awk -F: -v i="$x" '$3==i{print $1}' /etc/group | tr '\n' ' ')"; done
    for x in $(cut -d: -f1 /etc/group | sort | uniq -d); do warn "Duplicate group name $x"; done
    for g in $(cut -d: -f4 /etc/passwd | sort -u); do getent group "$g" >/dev/null || warn "A user has primary GID $g, which has no group"; done
    pwck -r 2>&1 | grep -v 'no changes' | sed 's/^/    /'
    for u in $(awk -F: '($2 ~ /^\$1\$/ || length($2)==13) {print $1}' /etc/shadow); do
        warn "$u has a weak (MD5 or DES) password hash"
        [ "$u" = "$SELF_USER" ] && continue
        [ -n "$TEMP_PASS" ] && ask "Reset $u to the temporary password with a strong hash?" y && echo "$u:$TEMP_PASS" | chpasswd && log "Rehashed $u"
    done
    for u in $(awk -F: '$2!~/^[!*]/ && $2!="" {print $1}' /etc/shadow 2>/dev/null); do
        x="$(id -u "$u" 2>/dev/null)"
        [ -n "$x" ] && [ "$x" -gt 0 ] && [ "$x" -lt 1000 ] || continue
        in_list "$u" "$ADMINS $USERS" && continue
        warn "System account $u has a usable password"
        ask "Lock the password of $u?" y && usermod -L "$u" && log "Locked $u"
    done
    for u in $(human_users); do
        in_list "$u" "$ADMINS" && continue
        sudo -l -U "$u" 2>/dev/null | grep -q 'may run' && warn "$u is not an admin but sudo -l shows rights: $(sudo -l -U "$u" 2>/dev/null | tail -n +2 | tr -s ' ' | tr '\n' ' ')"
    done
    awk -F: '$3>=1000 && $3<65534 {print $1":"$6}' /etc/passwd > "$WORK/homes.txt"
    while IFS=: read -r u h; do
        [ -n "$h" ] || continue
        case "$(getent passwd "$u" | cut -d: -f7)" in */nologin|*/false) continue;; esac
        [ -d "$h" ] || { warn "$u has no home directory ($h)"; continue; }
        [ "$(stat -c %U "$h")" = "$u" ] || warn "$h is owned by $(stat -c %U "$h"), not $u"
        find "$h" -maxdepth 1 -name '.*' -type f -perm /022 2>/dev/null | while read -r f; do chmod go-w "$f"; log "Removed group/other write from $f"; done
        for f in .netrc .forward .rhosts .shosts .ssh/authorized_keys2 .ssh/rc; do
            [ -e "$h/$f" ] || continue
            warn "$h/$f exists"
            ask "Delete $h/$f?" y && { bk "$h/$f"; rm -f "${h:?}/${f:?}"; log "Deleted $h/$f"; }
        done
        for d in "$h/.config/systemd/user" "$h/.local/share/systemd/user"; do
            [ -d "$d" ] && find "$d" -type f \( -name '*.service' -o -name '*.timer' -o -name '*.socket' \) 2>/dev/null | while read -r f; do warn "User systemd unit: $f -> $(grep -E '^Exec' "$f" | head -1)"; done
        done
    done < "$WORK/homes.txt"
    [ -e /etc/ssh/sshrc ] && warn "/etc/ssh/sshrc runs at every SSH login: $(head -3 /etc/ssh/sshrc | tr '\n' ' ')"
    command -v sshd >/dev/null && sshd -T 2>/dev/null | grep -iE '^(authorizedkeysfile|authorizedkeyscommand|authorizedprincipalsfile) ' | grep -viE 'authorizedkeysfile \.ssh/authorized_keys( \.ssh/authorized_keys2)?$|authorizedkeyscommand none|authorizedprincipalsfile none' | while read -r l; do warn "sshd key setting: $l"; done
    for x in $(echo "$PATH" | tr ':' ' '); do
        [ -d "$x" ] || continue
        [ -L "$x" ] && continue
        [ "$(stat -c %U "$x")" = "root" ] || warn "PATH directory $x is not owned by root"
        [ -n "$(find "$x" -maxdepth 0 -perm /022 2>/dev/null)" ] && { warn "PATH directory $x is group or world writable"; chmod go-w "$x"; log "Fixed $x"; }
    done
    for f in /usr/local/bin/* /usr/local/sbin/*; do
        [ -f "$f" ] || continue
        x="$(basename "$f")"
        for d in /usr/bin /usr/sbin; do [ -e "$d/$x" ] && warn "$f shadows $d/$x and runs first"; done
    done
    grep -vE '^\s*(#|$)' /etc/shells 2>/dev/null | while read -r x; do [ -x "$x" ] || warn "/etc/shells lists missing shell $x"; done
    grep -E '^\s*Plugin' /etc/sudo.conf 2>/dev/null | grep -vE 'sudoers_policy|sudoers_io|sudoers_audit|group_file|system_group' | while read -r l; do warn "Odd sudo plugin: $l"; done
    for f in /etc/polkit-1/rules.d/*.rules /etc/polkit-1/localauthority/50-local.d/*.pkla /var/lib/polkit-1/localauthority/50-local.d/*.pkla; do
        [ -f "$f" ] || continue
        grep -qE 'polkit\.Result\.YES|Result(Any|Inactive|Active)=yes' "$f" || continue
        warn "polkit rule grants rights without a password: $f"; sed 's/^/        /' "$f" | head -15
        ask "Delete $f?" y && { bk "$f"; rm -f "${f:?}"; log "Deleted $f"; }
    done
    for f in /etc/udev/rules.d/*.rules; do
        [ -f "$f" ] || continue
        grep -qE 'RUN\+?=' "$f" && { warn "udev rule runs a program: $f"; grep -nE 'RUN\+?=' "$f" | sed 's/^/        /'; }
    done
    grep -rnE 'Pre-Invoke|Post-Invoke|Pre-Install-Pkgs' /etc/apt/apt.conf.d/ 2>/dev/null | grep -E '/tmp|/dev/shm|/home|nc |ncat|curl|wget|bash -c|python|perl|base64|/dev/tcp' | while read -r l; do warn "APT hook runs something odd: $l"; done
    grep -rhvE '^\s*(#|$|include)' /etc/ld.so.conf /etc/ld.so.conf.d/ 2>/dev/null | grep -E '^/(tmp|var/tmp|dev/shm|home|opt|root)' | while read -r l; do warn "Library path in a user-writable place: $l"; done
    find /dev -type f 2>/dev/null | grep -vE '^/dev/(shm|mqueue)/' | while read -r f; do warn "Regular file hiding in /dev: $f"; done
    find /tmp /var/tmp /dev/shm /var/www /srv /opt /usr/local /usr/share/games /etc /var/spool -xdev -maxdepth 4 \( -name '.*' -o -name '...' -o -name ' *' \) ! -name '.X*-lock' ! -name '.ICE-unix' ! -name '.X11-unix' ! -name '.font-unix' ! -name '.XIM-unix' ! -name '.Test-unix' ! -name '.pwd.lock' ! -name '.placeholder' ! -name '.keep' ! -name '.updated' ! -name '.htaccess' ! -name '.well-known' ! -name '.java' ! -name '.gitkeep' ! -name '.dpkg-*' 2>/dev/null | while read -r f; do warn "Hidden item: $f"; done
    lsattr -R /etc /root /home /usr/local /opt /var/www /srv 2>/dev/null | awk '$1 ~ /^[-a-zA-Z]+$/ && length($1)>=10 && $1 ~ /i/ && $2!="" {print $2}' | while read -r f; do warn "Immutable file: $f"; chattr -i "$f" 2>/dev/null && log "Removed immutable bit from $f"; done
    local badports="1234 1337 2222 4444 4445 5554 5555 6666 6667 6668 6669 6697 7000 7777 8888 9001 9050 9999 12345 12346 20034 27374 31337 54321 65534 65535"
    ss -tulpnH 2>/dev/null > "$WORK/listen.txt"
    while read -r line; do
        x="$(echo "$line" | awk '{print $5}' | sed -E 's/.*:([0-9]+)$/\1/')"
        in_list "$x" "$badports" && warn "Listener on backdoor-style port $x: $line"
    done < "$WORK/listen.txt"
    for d in /proc/[0-9]*; do
        x="$(readlink "$d/exe" 2>/dev/null)"
        case "$x" in *" (deleted)"|/tmp/*|/var/tmp/*|/dev/shm/*|/home/*|/run/user/*) warn "Process ${d#/proc/} runs $x: $(tr '\0' ' ' < "$d/cmdline" 2>/dev/null | cut -c1-150)";; esac
    done
    ip link 2>/dev/null | grep -q PROMISC && warn "A network interface is in promiscuous mode (packet sniffer?): $(ip link | grep PROMISC | awk -F: '{print $2}' | tr '\n' ' ')"
    grep -E '^\s*nameserver' /etc/resolv.conf 2>/dev/null | sed 's/^/    DNS: /'
    if command -v modinfo >/dev/null; then
        lsmod | awk 'NR>1{print $1}' | while read -r x; do
            f="$(modinfo -n "$x" 2>/dev/null)"
            case "$f" in ""|"(builtin)") continue;; esac
            dpkg -S "$f" >/dev/null 2>&1 || dpkg -S "${f#/usr}" >/dev/null 2>&1 || warn "Kernel module $x ($f) is not from a package"
        done
    fi
    cat /var/lib/dpkg/info/*.list 2>/dev/null | awk '{print; if ($0 ~ /^\/(bin|sbin|lib|lib32|lib64|libx32)\//) print "/usr"$0}' | sort -u > "$WORK/dpkg_files.txt"
    for d in /usr/bin /usr/sbin /usr/lib/x86_64-linux-gnu/security /etc/pam.d /etc/init.d /etc/update-motd.d /etc/profile.d /etc/network/if-up.d /etc/NetworkManager/dispatcher.d /usr/lib/systemd/system-generators /etc/systemd/system-generators /usr/lib/systemd/system; do
        [ -d "$d" ] && find "$d" -maxdepth 1 -type f 2>/dev/null
    done | sed -E 's#^/(bin|sbin|lib|lib32|lib64)/#/usr/\1/#' | sort -u > "$WORK/sys_files.txt"
    comm -13 "$WORK/dpkg_files.txt" "$WORK/sys_files.txt" | grep -vE '/etc/pam\.d/common-|/(99-tmout\.sh|99-umask\.sh|bash_completion\.sh|apps-bin-path\.sh|flatpak\.sh|vte-2\.91\.sh)$' | while read -r f; do warn "Not from any package: $f"; done
    if ask "Run dpkg --verify to find changed package files, then reinstall those packages (finds trojaned binaries, 1 to 3 minutes)?" y; then
        dpkg --verify 2>/dev/null | awk '$1 ~ /5/ && $2!="c"' | grep -vE '/usr/share/(doc|man|locale|info|help)/' > "$WORK/dpkg_verify.txt"
        if [ -s "$WORK/dpkg_verify.txt" ]; then
            sed 's/^/    /' "$WORK/dpkg_verify.txt"
            awk '{print $NF}' "$WORK/dpkg_verify.txt" | while read -r f; do dpkg -S "$f" 2>/dev/null | head -1 | cut -d: -f1 | tr ',' '\n' | tr -d ' '; done | sort -u | grep -v '^$' > "$WORK/reinstall.txt"
            warn "Packages with changed files: $(tr '\n' ' ' < "$WORK/reinstall.txt")"
            ask "Reinstall those packages from the official mirror?" y && xargs -a "$WORK/reinstall.txt" apt-get install --reinstall -y -q >/dev/null 2>&1 && log "Reinstalled changed packages"
        else
            log "dpkg --verify: no changed package files"
        fi
    fi
    systemctl mask debug-shell.service >/dev/null 2>&1 && log "debug-shell masked"
    for x in whoopsie prelink; do pkg_installed "$x" && ask "Purge $x (CIS: not needed)?" y && apt-get purge -y -q "$x" >/dev/null 2>&1 && log "Purged $x"; done
    if pkg_installed bluez && ! is_critical bluetooth; then ask "Disable Bluetooth (not in the critical list)?" n && { systemctl disable --now bluetooth >/dev/null 2>&1; systemctl mask bluetooth >/dev/null 2>&1; log "Bluetooth disabled"; }; fi
    if systemctl cat gnome-remote-desktop.service >/dev/null 2>&1 && ! is_critical rdp; then systemctl disable --now gnome-remote-desktop >/dev/null 2>&1 && log "GNOME remote desktop off"; fi
    if [ -f /etc/rsyslog.conf ]; then grep -q 'FileCreateMode' /etc/rsyslog.conf || { echo '$FileCreateMode 0640' >> /etc/rsyslog.conf; systemctl restart rsyslog 2>/dev/null; log "rsyslog creates logs as 0640"; }; fi
    ask "Remove group write and other access from files in /var/log (CIS)?" y && find /var/log -type f -perm /037 -exec chmod g-wx,o-rwx {} + 2>/dev/null && log "Log file permissions tightened"
    if [ -d /etc/audit/rules.d ]; then
        cat > /etc/audit/rules.d/98-cis-extra.rules <<'EOF'
-a always,exit -F arch=b64 -S adjtimex,settimeofday,clock_settime -k time-change
-w /etc/localtime -p wa -k time-change
-w /etc/issue -p wa -k system-locale
-w /etc/issue.net -p wa -k system-locale
-w /etc/hostname -p wa -k system-locale
-w /etc/network/ -p wa -k system-locale
-w /etc/apparmor/ -p wa -k MAC-policy
-w /etc/apparmor.d/ -p wa -k MAC-policy
-w /var/log/wtmp -p wa -k session
-w /var/log/btmp -p wa -k session
-w /var/run/utmp -p wa -k session
-a always,exit -F arch=b64 -S mount -F auid>=1000 -F auid!=4294967295 -k mounts
-a always,exit -F arch=b64 -S chown,fchown,lchown,fchownat -F auid>=1000 -F auid!=4294967295 -k perm_mod
-a always,exit -F arch=b64 -S setxattr,lsetxattr,fsetxattr,removexattr,lremovexattr,fremovexattr -F auid>=1000 -F auid!=4294967295 -k perm_mod
-a always,exit -F arch=b64 -S creat,open,openat,truncate,ftruncate -F exit=-EACCES -F auid>=1000 -F auid!=4294967295 -k access
-a always,exit -F arch=b64 -S creat,open,openat,truncate,ftruncate -F exit=-EPERM -F auid>=1000 -F auid!=4294967295 -k access
-a always,exit -F path=/usr/bin/sudo -F perm=x -F auid>=1000 -F auid!=4294967295 -k privileged
-a always,exit -F path=/usr/bin/su -F perm=x -F auid>=1000 -F auid!=4294967295 -k privileged
-a always,exit -F path=/usr/bin/passwd -F perm=x -F auid>=1000 -F auid!=4294967295 -k privileged
-a always,exit -F path=/usr/sbin/usermod -F perm=x -F auid>=1000 -F auid!=4294967295 -k privileged
-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules
EOF
        command -v augenrules >/dev/null && augenrules --load >/dev/null 2>&1 && log "Extra CIS audit rules loaded"
    fi
    if [ -f /etc/default/grub ] && [ -n "$TEMP_PASS" ] && command -v grub-mkpasswd-pbkdf2 >/dev/null && ! grep -q '^set superusers' /etc/grub.d/40_custom 2>/dev/null; then
        if ask "Set a GRUB menu password (user root, the temporary password; normal boot stays unrestricted)?" n; then
            x="$(printf '%s\n%s\n' "$TEMP_PASS" "$TEMP_PASS" | grub-mkpasswd-pbkdf2 2>/dev/null | awk '/grub\.pbkdf2/{print $NF}')"
            if [ -n "$x" ]; then
                bk /etc/grub.d/40_custom /etc/grub.d/10_linux
                printf 'set superusers="root"\npassword_pbkdf2 root %s\n' "$x" >> /etc/grub.d/40_custom
                grep -q -- '--unrestricted' /etc/grub.d/10_linux || sed -i -E 's/^(CLASS="--class gnu-linux --class gnu --class os)/\1 --unrestricted/' /etc/grub.d/10_linux
                update-grub >/dev/null 2>&1 && log "GRUB password set"
            fi
        fi
    fi
    if ask "Mount /tmp as tmpfs with nodev,nosuid,noexec (CIS; reboot applies it)?" n; then
        if [ -f /usr/share/systemd/tmp.mount ]; then
            cp /usr/share/systemd/tmp.mount /etc/systemd/system/tmp.mount
            sed -i -E 's/^Options=.*/Options=mode=1777,strictatime,nosuid,nodev,noexec,size=50%/' /etc/systemd/system/tmp.mount
            systemctl daemon-reload; systemctl enable tmp.mount >/dev/null 2>&1 && log "tmp.mount enabled"
        else
            grep -qE '\s/tmp\s' /etc/fstab || { echo "tmpfs /tmp tmpfs defaults,rw,nosuid,nodev,noexec,relatime,mode=1777 0 0" >> /etc/fstab; log "/tmp added to fstab"; }
        fi
    fi
    [ -f /var/run/reboot-required ] && warn "A reboot is needed to finish updates (kernel or libc). Reboot when the README allows."
    log "Deep checks done. Review every warning above; they are saved in $LOG"
}

m_forensics() {
    hdr "Forensics helper (read only)"
    local c a b
    while true; do
        echo " 1) Find files by name        2) Find files containing text   3) Hash a file (md5 sha1 sha256 sha512)"
        echo " 4) Decode base64/hex/rot13/binary/url  5) Files owned by a user  6) Files changed in the last N days"
        echo " 7) Which package owns a file and when it was installed            8) What is listening on a port"
        echo " 9) Login history and failed logins  10) User groups / group members 11) A user's shell history"
        echo "12) Strings and metadata of a file   13) Find a user by UID or group by GID   B) Back"
        read -r -p "Forensics choice: " c
        case "$c" in
            1) read -r -p "Name part: " a; find / -xdev -iname "*$a*" ! -path '/proc/*' 2>/dev/null | head -100;;
            2) read -r -p "Text: " a; read -r -p "Folder [/home]: " b; grep -rIil -- "$a" "${b:-/home}" 2>/dev/null | head -100;;
            3) read -r -p "File: " a; md5sum "$a"; sha1sum "$a"; sha256sum "$a"; sha512sum "$a";;
            4) read -r -p "Text to decode: " a
               echo "base64: $(echo "$a" | base64 -d 2>/dev/null)"
               echo "hex:    $(echo "$a" | tr -d ' ' | xxd -r -p 2>/dev/null)"
               echo "rot13:  $(echo "$a" | tr 'A-Za-z' 'N-ZA-Mn-za-m')"
               echo "binary: $(python3 -c 'import sys;print("".join(chr(int(b,2)) for b in sys.argv[1].split() if set(b)<=set("01")))' "$a" 2>/dev/null)"
               echo "url:    $(python3 -c 'import sys,urllib.parse;print(urllib.parse.unquote(sys.argv[1]))' "$a" 2>/dev/null)";;
            5) read -r -p "User: " a; find / -xdev -user "$a" ! -path '/proc/*' ! -path "/home/$a/*" 2>/dev/null | head -100;;
            6) read -r -p "Days: " a; find / -xdev -type f -mtime "-${a:-2}" ! -path '/proc/*' ! -path '/sys/*' ! -path '/var/lib/*' ! -path '/var/cache/*' ! -path '/var/log/*' ! -path '/root/cp_work/*' ! -path '*/.cache/*' ! -path '*/.mozilla/*' 2>/dev/null | head -150;;
            7) read -r -p "File or package: " a; dpkg -S "$a" 2>/dev/null; grep -h " install $a" /var/log/dpkg.log* 2>/dev/null; zgrep -h " install $a" /var/log/dpkg.log.*.gz 2>/dev/null; grep -h -- "$a" /var/log/apt/history.log 2>/dev/null | tail -5;;
            8) read -r -p "Port: " a; ss -tulpn | grep -E ":$a\b"; for b in $(ss -tulpnH | grep -E ":$a\b" | grep -oP 'pid=\K[0-9]+' | sort -u); do echo "pid $b exe $(readlink -f /proc/"$b"/exe) cmd $(tr '\0' ' ' < /proc/"$b"/cmdline)"; done;;
            9) last -n 30; lastb -n 30 2>/dev/null; journalctl _COMM=sshd --no-pager 2>/dev/null | tail -20; grep -hE 'Failed password|Accepted|session opened' /var/log/auth.log 2>/dev/null | tail -20;;
            10) read -r -p "User or group: " a; id "$a" 2>/dev/null; getent group "$a";;
            11) read -r -p "User: " a; b="$(getent passwd "$a" | cut -d: -f6)"; [ -n "$b" ] && cat "$b/.bash_history" "$b/.zsh_history" "$b/.python_history" "$b/.mysql_history" 2>/dev/null | tail -100;;
            12) read -r -p "File: " a; file "$a"; command -v exiftool >/dev/null && exiftool "$a"; strings -n 6 "$a" 2>/dev/null | head -60;;
            13) read -r -p "UID or GID number: " a; getent passwd "$a"; getent group "$a";;
            b|B) break;;
        esac
        echo
    done
}

m_browser_users() {
    hdr "Per-user Firefox and Chrome settings"
    local prof o
    for prof in /home/*/.mozilla/firefox/*.default* /home/*/snap/firefox/common/.mozilla/firefox/*.default* /root/.mozilla/firefox/*.default*; do
        [ -d "$prof" ] || continue
        bk "$prof/user.js" "$prof/prefs.js"
        grep -E 'network\.proxy\.(http|ssl|socks|autoconfig_url)"|network\.proxy\.type", [124]' "$prof/prefs.js" 2>/dev/null | while read -r l; do warn "Proxy set in $prof: $l"; done
        [ -d "$prof/extensions" ] && ls "$prof/extensions" 2>/dev/null | while read -r l; do warn "Firefox extension in $prof: $l"; done
        cat > "$prof/user.js" <<'EOF'
user_pref("dom.disable_open_during_load", true);
user_pref("privacy.popups.showBrowserMessage", true);
user_pref("xpinstall.whitelist.required", true);
user_pref("extensions.blocklist.enabled", true);
user_pref("browser.safebrowsing.malware.enabled", true);
user_pref("browser.safebrowsing.phishing.enabled", true);
user_pref("browser.safebrowsing.downloads.enabled", true);
user_pref("browser.safebrowsing.downloads.remote.block_dangerous", true);
user_pref("browser.safebrowsing.downloads.remote.block_dangerous_host", true);
user_pref("browser.safebrowsing.downloads.remote.block_potentially_unwanted", true);
user_pref("browser.safebrowsing.downloads.remote.block_uncommon", true);
user_pref("browser.contentblocking.category", "strict");
user_pref("privacy.donottrackheader.enabled", true);
user_pref("privacy.globalprivacycontrol.enabled", true);
user_pref("dom.security.https_only_mode", true);
user_pref("signon.rememberSignons", false);
user_pref("signon.autofillForms", false);
user_pref("network.proxy.type", 5);
user_pref("security.tls.version.min", 3);
user_pref("security.ssl.require_safe_negotiation", true);
user_pref("app.update.auto", true);
user_pref("browser.download.useDownloadDir", false);
EOF
        o="$(stat -c %U "$prof")"; chown "$o":"$o" "$prof/user.js" 2>/dev/null
        log "Firefox prefs set for $prof"
    done
    for prof in /home/*/.config/google-chrome/Default /home/*/.config/chromium/Default; do
        [ -d "$prof/Extensions" ] || continue
        ls "$prof/Extensions" 2>/dev/null | while read -r l; do warn "Chrome extension in $prof: $l (look it up in chrome://extensions)"; done
    done
}

m_pastrounds() {
    hdr "Checks from your past training rounds"
    if grep -rqsE 'snapshot\.debian\.org|snapshot\.ubuntu\.com|old-releases' /etc/apt/sources.list /etc/apt/sources.list.d/; then
        err "apt uses a frozen snapshot archive, so upgrades find nothing new (your Debian round):"
        grep -rnsE 'snapshot\.debian\.org|snapshot\.ubuntu\.com|old-releases' /etc/apt/sources.list /etc/apt/sources.list.d/ | sed 's/^/        /'
        warn "Run option 12 and let it rewrite the sources, then full-upgrade"
    fi
    grep -rlsE 'Check-Valid-Until|Acquire::Check-Date' /etc/apt/apt.conf.d/ | while read -r f; do warn "apt validity check turned off in $f"; ask "Delete $f?" y && { bk "$f"; rm -f "$f"; log "Deleted $f"; }; done
    local rcp t
    rcp="$(dpkg -l 2>/dev/null | awk '$1=="rc"{print $2}')"
    if [ -n "$rcp" ]; then
        for t in $rcp; do
            if in_list "$t" "$(bad_pkgs)" || echo "$t" | grep -qiE 'kismet|john|hydra|nmap|wireshark|ettercap|aircrack|hashcat|ophcrack|netcat|freeciv|minetest|telnet|vsftpd|transmission|deluge|medusa|nikto|sqlmap'; then
                warn "Removed but not purged (config left): $t"
                ask "Purge $t?" y && DEBIAN_FRONTEND=noninteractive apt-get purge -y -q "$t" >/dev/null 2>&1 && log "Purged $t"
            fi
        done
        echo "Other removed packages with config left: $(dpkg -l | awk '$1=="rc"{print $2}' | tr '\n' ' ')"
    fi
    for f in /etc/udev/rules.d/*.rules; do
        [ -f "$f" ] || continue
        echo "$f" | grep -qiE 'kismet|ubertooth|hackrf|rtl-?sdr|aircrack|wireshark|usbmon' && { warn "udev rule left by a tool: $f"; ask "Delete $f?" y && { bk "$f"; rm -f "$f"; log "Deleted $f"; }; }
    done
    local d tr
    for d in /root /home/*; do
        [ -d "$d" ] || continue
        for t in .kismet .john .msf4 .sqlmap .hashcat .nmap .wireshark .ettercap .hydra .BurpSuite .zenmap .aircrack .minetest .freeciv .local/share/freeciv; do
            [ -e "$d/$t" ] && { warn "Tool folder: $d/$t"; ask "Delete $d/$t?" y && { mkdir -p "$BACKUP/toolfolders"; cp -a "$d/$t" "$BACKUP/toolfolders/" 2>/dev/null; rm -rf "${d:?}/${t:?}"; log "Deleted $d/$t"; }; }
        done
        tr="$d/.local/share/Trash"
        if [ -d "$tr/files" ] && [ -n "$(ls -A "$tr/files" 2>/dev/null)" ]; then
            warn "Trash in $d still holds files (deleting in the file manager only moves them here):"
            ls -A "$tr/files" | sed 's/^/        /'
            ask "Empty $tr (answer forensics first)?" y && { rm -rf "${tr:?}/files" "${tr:?}/info"; mkdir -p "$tr/files" "$tr/info"; log "Emptied $tr"; }
        fi
    done
    for f in /etc/pam.d/common-password /etc/pam.d/system-auth; do
        [ -f "$f" ] || continue
        if [ "$(grep -E 'pam_unix\.so' "$f" | grep -oE 'remember=[0-9]+' | wc -l)" -gt 1 ]; then
            bk "$f"; sed -i -E '/pam_unix\.so/ { s/\sremember=[0-9]+//g; s/$/ remember=5/ }' "$f"; log "Removed duplicate remember= in $f"
        fi
    done
    [ -f /etc/security/opasswd ] || { touch /etc/security/opasswd; chmod 600 /etc/security/opasswd; log "Created /etc/security/opasswd (stops the passwd token error after remember=5)"; }
    if lsattr /etc/shadow /etc/passwd /etc/group /etc/gshadow 2>/dev/null | grep -qE '^[^ ]*i'; then
        warn "Immutable bit set on an account file (passwd changes will fail):"; lsattr /etc/shadow /etc/passwd /etc/group /etc/gshadow | grep -E '^[^ ]*i' | sed 's/^/        /'
        ask "Clear the immutable bit?" y && chattr -i /etc/shadow /etc/passwd /etc/group /etc/gshadow 2>/dev/null
    fi
    if pkg_installed lightdm && [ ! -d /etc/lightdm/lightdm.conf.d ]; then mkdir -p /etc/lightdm/lightdm.conf.d; log "Created /etc/lightdm/lightdm.conf.d (missing on your Debian image)"; fi
    if command -v snap >/dev/null && snap list firefox >/dev/null 2>&1 && ls /etc/apt/sources.list.d/mozillateam* >/dev/null 2>&1; then
        warn "Firefox is a snap but the Mozilla PPA is set up; your Ubuntu README wanted the PPA build, not the snap"
    fi
    for p in $(bad_pkgs); do pkg_installed "$p" && ! in_list "$p" "$AUTHORIZED_PKGS" && warn "Still installed (an upgrade can pull games such as Freeciv back): $p"; done
    local nh
    nh="$(awk -F: '($2=="" ){print $1}' /etc/shadow)"
    [ -n "$nh" ] && err "Empty password field (root counted for 4 points in a past Mint key): $nh"
    passwd -S root 2>/dev/null | awk '{print $2}' | grep -q '^L' || warn "root is not locked; README rules usually say never log in as root (option 4 locks it)"
    log "Kept: /opt/CyberPatriot (its .wav files are the scoring sounds), ccsclient.service, /root/.fltk (the ID window)"
    echo "    Reminders: paste one line at a time (pasted lines can run together or pick up ^[[200~);"
    echo "    on Debian sysctl lives in /sbin, so use sudo /sbin/sysctl; check the score after each change."
}

m_extra() {
    hdr "Extra checks from past rounds and public checklists"
    local g u f x n rest tmp pid comm exe p latest unit
    for g in nopasswdlogin autologin; do
        getent group "$g" >/dev/null || continue
        x="$(getent group "$g" | cut -d: -f4)"
        [ -n "$x" ] && { warn "Group $g lets these users log in without a password: $x"; ask "Clear all members of $g?" y && gpasswd -M "" "$g" >/dev/null && log "Cleared $g"; }
    done
    for f in /etc/pam.d/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in lightdm|lightdm-autologin|gdm-autologin|gdm-password) continue;; esac
        grep -nE '^\s*auth\s+sufficient\s+pam_(succeed_if|permit)\.so' "$f" | while read -r x; do warn "Login bypass rule in $f: $x"; done
    done
    for f in /etc/sudoers /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        grep -nE '^\s*[A-Za-z_][A-Za-z0-9_.-]*\s+ALL\s*=' "$f" | while IFS=: read -r n rest; do
            u="$(echo "$rest" | awk '{print $1}')"
            [ "$u" = "root" ] && continue
            in_list "$u" "$ADMINS" && continue
            warn "$f line $n gives sudo to $u, who is not a README admin: $rest"
            if ask "Comment out that line?" y; then
                tmp="$(mktemp)"; sed "${n}s/^/#/" "$f" > "$tmp"
                visudo -c -f "$tmp" >/dev/null 2>&1 && cat "$tmp" > "$f" && log "Removed sudo rule for $u in $f"
                rm -f "$tmp"
            fi
        done
    done
    for x in /proc/[0-9]*; do
        pid="${x#/proc/}"
        exe="$(readlink -f "$x/exe" 2>/dev/null)"; [ -n "$exe" ] || continue
        comm="$(cat "$x/comm" 2>/dev/null)"
        case "$(basename "$exe")" in
            perl*|python*|ruby*|php*|bash|sh|dash|nc|ncat|nc.traditional|netcat|socat|node)
                case "$comm" in
                    perl*|python*|ruby*|php*|bash|sh|dash|nc|ncat|netcat|socat|node|sudo|su|login|networkd-dispat|unattended-upgr|update-notifier|blueman*|mint*|cinnamon*|nemo*|gnome*|ibus*|software-prope*|update-manager|apport*|xapp*|onboard|orca|hp-*|gufw*|fail2ban*|firewalld|cupsd|ufw*|"") ;;
                    *) warn "Process $pid calls itself '$comm' but runs $exe (disguised script?): $(tr '\0' ' ' < "$x/cmdline" 2>/dev/null | cut -c1-150)";;
                esac;;
        esac
    done
    if [ -d /var/www ]; then
        find /var/www -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.gif' -o -iname '*.ico' -o -iname '*.txt' -o -iname '*.css' -o -iname '*.js' \) -size -5M -exec grep -la '<?php' {} + 2>/dev/null | while read -r f; do warn "PHP code hidden in a non-PHP file: $f"; done
        find /var/www -type f -ipath '*upload*' \( -iname '*.php*' -o -iname '*.phtml' -o -iname '*.pl' -o -iname '*.py' -o -iname '*.sh' -o -iname '*.cgi' \) 2>/dev/null | while read -r f; do warn "Script in an upload folder: $f"; done
        grep -rnsE 'AddType|AddHandler|SetHandler|php_value|auto_prepend_file' /var/www --include='.htaccess' --include='.user.ini' | while read -r x; do warn "Web config that can run uploads as code: $x"; done
    fi
    if [ -f /etc/samba/smb.conf ]; then
        awk '/^[[:space:]]*\[/{s=$0} tolower($0) ~ /browse?able[[:space:]]*=[[:space:]]*no/{print s}' /etc/samba/smb.conf | sort -u | while read -r x; do warn "Hidden Samba share $x: check the README"; done
        grep -E '^\s*\[[^]]*\$\]' /etc/samba/smb.conf | grep -viE '\[(print|ipc)\$\]' | while read -r x; do warn "Hidden Samba share $x: check the README"; done
    fi
    for unit in /etc/systemd/system/*.service /etc/systemd/system/*/*.service /lib/systemd/system/*.service; do
        [ -f "$unit" ] && [ ! -L "$unit" ] || continue
        grep -hE '^\s*Exec(Start|StartPre|StartPost)=' "$unit" 2>/dev/null | sed -E 's/^\s*Exec[A-Za-z]*=[-@:+!]*//; s/\s.*//' | while read -r p; do
            case "$p" in /*) ;; *) continue;; esac
            [ -e "$p" ] || continue
            dpkg -S "$p" >/dev/null 2>&1 || dpkg -S "${p#/usr}" >/dev/null 2>&1 || dpkg -S "/usr$p" >/dev/null 2>&1 || warn "Service $unit runs $p, which no package owns"
        done
    done
    for x in /usr/local/lib/python3*/dist-packages /usr/lib/python3/dist-packages; do
        [ -d "$x" ] || continue
        ls "$x" 2>/dev/null | grep -iE '^(scapy|impacket|pwntools|pwn|sqlmap|paramiko_backdoor|keylogger|pynput)' | while read -r p; do warn "Python hacking or keylogger module: $x/$p"; done
    done
    latest="$(ls /boot/vmlinuz-* 2>/dev/null | sed 's#/boot/vmlinuz-##' | sort -V | tail -1)"
    [ -n "$latest" ] && [ "$latest" != "$(uname -r)" ] && warn "Running kernel $(uname -r) but $latest is installed. Reboot so the kernel update scores."
    log "Extra checks done"
}

menu() {
    echo
    echo "${BLU}CyberPatriot Linux hardening ($DISTRO $CODENAME)${RST}"
    echo " 1) Recon report (read only; run first, before forensics)"
    echo " 2) Users and groups"
    echo " 3) Password, aging and lockout policy"
    echo " 4) sudo and root"
    echo " 5) File permissions, SUID, capabilities"
    echo " 6) Kernel/sysctl"
    echo " 7) Firewall"
    echo " 8) Critical service hardening and unneeded services"
    echo " 9) Prohibited software"
    echo "10) Media files and plaintext secrets"
    echo "11) Backdoors and persistence"
    echo "12) Sources and updates"
    echo "13) Login screen and desktop settings"
    echo "14) Auditing, logging, AppArmor"
    echo "15) Browser policies"
    echo "16) Other settings"
    echo "17) Verify"
    echo "18) Deep checks (CIS/STIG extras, hidden persistence, dpkg --verify)"
    echo "19) Per-user Firefox and Chrome settings"
    echo "20) Forensics helper (find, hash, decode, history)"
    echo "21) Checks from your past training rounds"
    echo "22) Extra checks (passwordless groups, sudoers users, disguised processes, hidden shares, web uploads)"
    echo " A) Run 12, then 2 to 16, 18, 19, 21, 22, then 17"
    echo " Q) Quit"
}

run_all() {
    m_updates; m_users; m_password_policy; m_sudo; m_perms; m_sysctl; m_firewall; m_services; m_software; m_media; m_backdoors; m_display; m_audit_logging; m_browser; m_misc; m_deep; m_browser_users; m_pastrounds; m_extra; m_verify
}

main() {
    need_root
    mkdir -p "$WORK" "$BACKUP"; chmod 700 "$WORK"
    : > "$LOG"; : > "$REPORT"
    detect_distro
    command -v sudo >/dev/null 2>&1 || { warn "sudo is not installed (common on Debian)"; apt-get install -y -q sudo >/dev/null 2>&1 && log "Installed sudo"; }
    case "${1:-}" in --auto) AUTO=1;; esac
    load_config
    save_config
    if [ -z "$SELF_USER" ] || ! id "$SELF_USER" >/dev/null 2>&1; then err "SELF_USER '$SELF_USER' does not exist. Fix cp.conf."; exit 1; fi
    in_list "$SELF_USER" "$ADMINS" || ADMINS="$ADMINS $SELF_USER"
    warn "Read the README and answer forensics questions before cleanup modules."
    while true; do
        menu
        read -r -p "Choice: " c
        case "$c" in
            1) m_recon;; 2) m_users;; 3) m_password_policy;; 4) m_sudo;; 5) m_perms;; 6) m_sysctl;; 7) m_firewall;; 8) m_services;; 9) m_software;; 10) m_media;; 11) m_backdoors;; 12) m_updates;; 13) m_display;; 14) m_audit_logging;; 15) m_browser;; 16) m_misc;; 17) m_verify;; 18) m_deep;; 19) m_browser_users;; 20) m_forensics;; 21) m_pastrounds;; 22) m_extra;;
            a|A) run_all;;
            q|Q) break;;
            *) echo "Unknown choice";;
        esac
    done
}

main "$@"
