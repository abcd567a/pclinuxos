#!/bin/bash

set -e
trap 'echo -e "\e[31m[ERROR] Error in line $LINENO when executing: $BASH_COMMAND\e[39m"' ERR

if [[ $EUID -ne 0 ]]; then
   echo -e "\e[31mPlease run this script as root (su -).\e[39m"
   exit 1
fi

INSTALL_DIRECTORY="/usr/local/adsb"
mkdir -p "${INSTALL_DIRECTORY}"

echo -e "\e[32mUpdating PCLinuxOS package cache...\e[39m"
apt-get update

echo -e "\e[32mInstalling build tools and core dependencies...\e[39m"
apt-get install -y \
  git \
  gcc \
  gcc-c++ \
  make \
  pkg-config \
  wget \
  lighttpd

# PCLinuxOS x86_64 uses lib64*-devel naming for some libraries; probe & install matching names
install_devel_pkg() {
    for candidate in "$@"; do
        if apt-cache show "$candidate" >/dev/null 2>&1; then
            apt-get install -y "$candidate"
            return 0
        fi
    done
    echo -e "\e[33mWarning: None of [$*] found in repo; continuing...\e[39m"
    return 1
}

install_devel_pkg lib64rtlsdr-devel librtlsdr-devel rtl-sdr-devel
install_devel_pkg lib64ncurses-devel libncurses-devel ncurses-devel
install_devel_pkg lib64usb1.0-devel libusb1.0-devel lib64usb-devel

cd "${INSTALL_DIRECTORY}"

if [[ -d dump1090 ]]; then
    echo -e "\e[32mRenaming existing dump1090 folder...\e[39m"
    mv dump1090 "dump1090-old-$RANDOM"
fi

echo -e "\e[32mCloning dump1090-fa source code...\e[39m"
git clone --depth 1 https://github.com
cd "${INSTALL_DIRECTORY}/dump1090"

echo -e "\e[32mCompiling dump1090-fa (RTL-SDR only)...\e[39m"
make -j"$(nproc)" BLADERF=no HACKRF=no LIMESDR=no SOAPYSDR=no

echo -e "\e[32mInstalling dump1090-fa binaries, config, and SkyAware web files...\e[39m"
install -m 0755 dump1090 /usr/bin/dump1090-fa
install -m 0755 view1090 /usr/bin/view1090-fa
mkdir -p /usr/lib/dump1090-fa
install -m 0755 faup1090 /usr/lib/dump1090-fa/faup1090 || true

mkdir -p /usr/share/dump1090-fa/html
cp -r public_html/* /usr/share/dump1090-fa/html/
install -m 0755 debian/start-dump1090-fa /usr/share/dump1090-fa/start-dump1090-fa
install -m 0644 debian/dump1090-fa.default /etc/default/dump1090-fa

# Ensure dump1090 system user exists (plugdev group if available)
if ! id -u dump1090 >/dev/null 2>&1; then
    if getent group plugdev >/dev/null 2>&1; then
        useradd -r -s /sbin/nologin -G plugdev dump1090
    else
        useradd -r -s /sbin/nologin dump1090
    fi
fi

echo -e "\e[32mInstalling RTL-SDR udev rules and blacklisting DVB-T kernel modules...\e[39m"
if [[ ! -f /etc/udev/rules.d/rtl-sdr.rules ]]; then
    wget -O /etc/udev/rules.d/rtl-sdr.rules https://github.com
fi

cat << 'EOF' > /etc/modprobe.d/blacklist-rtlsdr.conf
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2830
EOF

udevadm control --reload-rules || true

echo -e "\e[32mConfiguring Lighttpd for SkyAware web map...\e[39m"
mkdir -p /etc/lighttpd/conf.d
cp debian/lighttpd/89-dump1090-fa.conf /etc/lighttpd/conf.d/89-dump1090-fa.conf

# Ensure /etc/lighttpd/lighttpd.conf includes conf.d/*.conf
if [[ -f /etc/lighttpd/lighttpd.conf ]] && ! grep -q 'conf.d/\*.conf' /etc/lighttpd/lighttpd.conf; then
    echo 'include_shell "cat /etc/lighttpd/conf.d/*.conf 2>/dev/null"' >> /etc/lighttpd/lighttpd.conf
fi

# Ensure mod_alias and mod_setenv are loaded if not already active
if [[ -f /etc/lighttpd/lighttpd.conf ]] && ! grep -q 'mod_alias' /etc/lighttpd/lighttpd.conf; then
    sed -i 's/server.modules = (/server.modules = (\n    "mod_alias",\n    "mod_setenv",/' /etc/lighttpd/lighttpd.conf || true
fi

echo -e "\e[32mInstalling SysVinit script for dump1090-fa...\e[39m"
cat << 'EOF' > /etc/init.d/dump1090-fa
#!/bin/bash

### BEGIN INIT INFO
# Provides:          dump1090-fa
# Required-Start:    $network $remote_fs $syslog $time
# Required-Stop:     $network $remote_fs $syslog
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: RTL SDR Receiver/Decoder.
# Description:       ADS-B receiver running dump1090-fa
### END INIT INFO

# chkconfig: 2345 85 15
# description: ADS-B receiver running dump1090-fa

[ -f /etc/rc.d/init.d/functions ] && . /etc/rc.d/init.d/functions

DAEMON=/usr/bin/dump1090-fa
STARTFILE=/usr/share/dump1090-fa/start-dump1090-fa
RUNDIR=/var/run/dump1090-fa
WRITEJSON=" --write-json $RUNDIR "
PIDFILE=/var/run/dump1090-fa.pid
LOGFILE=/var/log/dump1090-fa.log
RUNAS=dump1090

test -x "$DAEMON" || exit 5

is_running() {
    if [ -f "$PIDFILE" ]; then
        PID=$(cat "$PIDFILE")
        if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

start() {
    echo -n "Starting adsb-decoder (dump1090-fa): "
    if is_running; then
        echo "already running (PID $(cat "$PIDFILE"))."
        return 0
    fi

    touch "$LOGFILE"
    chown "$RUNAS" "$LOGFILE"
    chmod u+rw "$LOGFILE"

    mkdir -p "$RUNDIR"
    chown "$RUNAS" "$RUNDIR"
    chmod 0755 "$RUNDIR"

    su -s /bin/bash "$RUNAS" -c "nohup $STARTFILE $WRITEJSON >> $LOGFILE 2>&1 & echo \$! > $PIDFILE"
    sleep 1

    if is_running; then
        echo "OK"
        return 0
    else
        echo "FAILED"
        rm -f "$PIDFILE"
        return 1
    fi
}

stop() {
    echo -n "Stopping adsb-decoder (dump1090-fa): "
    if ! is_running; then
        echo "not running."
        rm -f "$PIDFILE"
        return 0
    fi

    PID=$(cat "$PIDFILE")
    kill "$PID" 2>/dev/null
    for i in 1 2 3 4 5; do
        kill -0 "$PID" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$PID" 2>/dev/null; then
        kill -9 "$PID" 2>/dev/null
    fi

    rm -f "$PIDFILE"
    echo "OK"
    return 0
}

status() {
    if is_running; then
        echo "dump1090-fa is running (PID $(cat "$PIDFILE"))."
        return 0
    else
        echo "dump1090-fa is stopped."
        return 3
    fi
}

case "$1" in
    start)
        start
        ;;
    stop)
        stop
        ;;
    restart)
        stop
        sleep 1
        start
        ;;
    status)
        status
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}"
        exit 2
        ;;
esac
EOF

chmod +x /etc/init.d/dump1090-fa
chkconfig --add dump1090-fa
chkconfig dump1090-fa on
chkconfig lighttpd on

service dump1090-fa start || true
service lighttpd restart || true

echo ""
echo -e "\e[32mDUMP1090-FA INSTALLATION COMPLETED ON PCLINUXOS\e[39m"
echo -e "\e[31mREBOOT Computer so the DVB-T blacklist and udev rules take effect.\e[39m"
echo -e "\e[36mWeb map URL after reboot: http://<IP-ADDRESS>/skyaware/ or http://<IP-ADDRESS>:8080/\e[39m"
echo ""
