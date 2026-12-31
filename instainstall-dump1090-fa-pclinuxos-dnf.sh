#!/bin/bash

set -e
trap 'echo -e "\e[31m[ERROR] Error in line $LINENO when executing: $BASH_COMMAND\e[39m"' ERR

if [[ $EUID -ne 0 ]]; then
   echo -e "\e[31mPlease run this script as root (su -).\e[39m"
   exit 1
fi

INSTALL_DIRECTORY="/usr/local/adsb"
mkdir -p "${INSTALL_DIRECTORY}"
echo " "
echo -e "\e[1;32mInstalling available build tools via DNF...\e[0;39m"
echo " "
sleep 3
dnf install -y --skip-unavailable \
  git \
  gcc \
  gcc-c++ \
  make \
  cmake \
  pkgconf-pkg-config \
  wget

# Helper: try installing any matching package name from PCLinuxOS DNF repos
install_first_match() {
    for candidate in "$@"; do
        if dnf info "$candidate" >/dev/null 2>&1; then
            dnf install -y "$candidate"
            return 0
        fi
    done
    return 1
}

install_first_match lib64ncurses-devel libncurses-devel ncurses-devel || true
install_first_match lib64usb1.0-devel libusb1.0-devel lib64usb-devel libusb-devel || true

# Check for librtlsdr headers; build Osmocom rtl-sdr from source if missing from repo
if ! install_first_match lib64rtlsdr-devel librtlsdr-devel rtl-sdr-devel; then
    if ! pkg-config --exists librtlsdr; then
        echo -e "\e[33mlibrtlsdr-devel not found in DNF repo; building Osmocom rtl-sdr from source...\e[39m"
        cd "${INSTALL_DIRECTORY}"
        rm -rf rtl-sdr
        git clone --depth 1 https://github.com/osmocom/rtl-sdr.git
        mkdir -p rtl-sdr/build && cd rtl-sdr/build
        cmake ../ -DINSTALL_UDEV_RULES=ON -DDETACH_KERNEL_DRIVER=ON -DCMAKE_INSTALL_PREFIX=/usr
        make -j"$(nproc)"
        make install
        ldconfig
    fi
fi

cd "${INSTALL_DIRECTORY}"

if [[ -d dump1090 ]]; then
    echo -e "\e[32mRenaming existing dump1090 folder...\e[39m"
    mv dump1090 "dump1090-old-$RANDOM"
fi

echo " "
echo -e "\e[1;32mCloning dump1090-fa source code...\e[0;39m"
echo " "
sleep 3
git clone --depth 1 https://github.com/flightaware/dump1090.git
cd "${INSTALL_DIRECTORY}/dump1090"
VER=$(head -1 debian/changelog | sed -E 's/.*\(([^)]+)\).*/\1/')
echo -e "\e[32mCompiling dump1090-fa (RTL-SDR only)...\e[39m"
sed -i 's/char strFl\[7\]/char strFl[16]/g' interactive.c
make -j"$(nproc)" BLADERF=no HACKRF=no LIMESDR=no SOAPYSDR=no DUMP1090_VERSION="$VER"

echo -e "\e[32mInstalling dump1090-fa binaries, config, and SkyAware web files...\e[39m"
install -m 0755 dump1090 /usr/bin/dump1090-fa
install -m 0755 view1090 /usr/bin/view1090-fa
mkdir -p /usr/lib/dump1090-fa
install -m 0755 faup1090 /usr/lib/dump1090-fa/faup1090 || true

mkdir -p /usr/share/dump1090-fa/html
cp -r public_html/* /usr/share/dump1090-fa/html/
install -m 0755 debian/start-dump1090-fa /usr/share/dump1090-fa/start-dump1090-fa
install -m 0644 debian/dump1090-fa.default /etc/default/dump1090-fa

if ! id -u dump1090 >/dev/null 2>&1; then
    if getent group plugdev >/dev/null 2>&1; then
        useradd -r -s /sbin/nologin -G plugdev dump1090
    else
        useradd -r -s /sbin/nologin dump1090
    fi
fi

echo " "
echo -e "\e[32mInstalling RTL-SDR udev rules and blacklisting DVB-T kernel modules...\e[39m"
echo " "
if [[ ! -f /etc/udev/rules.d/rtl-sdr.rules ]]; then
    wget -O /etc/udev/rules.d/rtl-sdr.rules https://githubusercontent.com/abcd567a/temp/master/rtl-sdr.rules
fi

cat << 'EOF' > /etc/modprobe.d/blacklist-rtlsdr.conf
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2830
EOF

udevadm control --reload-rules || true
echo " "
echo -e "\e[1;32mInstalling SysVinit script for dump1090-fa...\e[0;39m"
echo " "
sleep 3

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
LOGFILE=/var/log/dump1090-fa.log
RUNAS=dump1090

test -x "$DAEMON" || exit 5

get_pid() {
    pgrep -u "$RUNAS" -x dump1090-fa | head -n 1
}

is_running() {
    [ -n "$(get_pid)" ]
}

start() {
    echo -n "Starting adsb-decoder (dump1090-fa): "
    if is_running; then
        echo "already running (PID $(get_pid))."
        return 0
    fi

    touch "$LOGFILE"
    chown "$RUNAS" "$LOGFILE"
    chmod u+rw "$LOGFILE"

    mkdir -p "$RUNDIR"
    chown "$RUNAS" "$RUNDIR"
    chmod 0755 "$RUNDIR"

    su -s /bin/bash "$RUNAS" -c "nohup $STARTFILE $WRITEJSON >> $LOGFILE 2>&1 &"
    sleep 2

    if is_running; then
        echo "OK (PID $(get_pid))"
        return 0
    else
        echo "FAILED"
        return 1
    fi
}

stop() {
    echo -n "Stopping adsb-decoder (dump1090-fa): "
    if ! is_running; then
        echo "not running."
        return 0
    fi

    PID=$(get_pid)
    kill "$PID" 2>/dev/null
    for i in 1 2 3 4 5; do
        is_running || break
        sleep 1
    done
    if is_running; then
        kill -9 "$(get_pid)" 2>/dev/null
    fi

    echo "OK"
    return 0
}

status() {
    if is_running; then
        echo "dump1090-fa is running (PID $(get_pid))."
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
service dump1090-fa status || true

chkconfig --add dump1090-fa
chkconfig dump1090-fa on
service dump1090-fa start || true

echo " "
echo -e "\e[1;32mSetting up web server for SkyAware map...\e[0;39m"
echo " "
sleep 3
if install_first_match nginx; then
    mkdir -p /etc/nginx/conf.d

    # Prevent duplicate default_server conflict with stock nginx.conf on port 80
    if [ -f /etc/nginx/nginx.conf ]; then
        cp -n /etc/nginx/nginx.conf /etc/nginx/nginx.conf.bak
        sed -i 's/listen[[:space:]]\+80[[:space:]]\+default_server;/listen 80;/g' /etc/nginx/nginx.conf
        sed -i 's/listen[[:space:]]\+\[::\]:80[[:space:]]\+default_server;/listen [::]:80;/g' /etc/nginx/nginx.conf
    fi

    cat << 'EOF' > /etc/nginx/conf.d/dump1090-fa.conf
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    listen 8080;
    listen [::]:8080;
    server_name _;

    # Redirect root and slash-less /skyaware to /skyaware/
    location = / {
        return 301 /skyaware/;
    }

    location = /skyaware {
        return 301 /skyaware/;
    }

    # Live aircraft JSON data (1090 MHz & optional 978 MHz UAT)
    location /skyaware/data/ {
        alias /var/run/dump1090-fa/;
        add_header Access-Control-Allow-Origin *;
    }

    location /skyaware/data-978/ {
        alias /var/run/skyaware978/;
        add_header Access-Control-Allow-Origin *;
    }

    # SkyAware web interface
    location /skyaware/ {
        alias /usr/share/dump1090-fa/html/;
        index index.html;
    }
}
EOF

echo -e "\e[1;32mOpening Firewall for Skyaware map (8080/tcp and 80/tcp)\e[0;39m"
ufw allow 8080/tcp
ufw allow 80/tcp


    NGINX_USER=$(id -u nginx >/dev/null 2>&1 && echo "nginx" || echo "nobody")
    sed -i "s/_USER_/${NGINX_USER}/g" /etc/nginx/nginx.conf
    nginx -t

    chkconfig nginx on || true
    service nginx restart || true
    echo -e "\e[1;36mNginx configured! Open any one of following 2 addresses in browser\e[0;39m"
    echo -e "\e[1;36m       $(ip route | grep -m1 -o -P 'src \K[0-9,.]*'):8080/skyaware/\e[0;39m"
    echo -e "\e[1;36m       $(ip route | grep -m1 -o -P 'src \K[0-9,.]*')/skyaware/\e[0;39m"
else
    echo -e "\e[1;33mNote: Neither lighttpd nor nginx was installed automatically.\e[0;39m"
    echo -e "\e[1;33mCheck available web servers with: dnf search nginx httpd\e[0;39m"
fi

echo ""
echo -e "\e[1;32mDUMP1090-FA INSTALLATION COMPLETED ON PCLINUXOS\e[0;39m"
echo -e "\e[1;31mREBOOT Computer so the DVB-T blacklist and udev rules take effect.\e[0;39m"
echo ""
