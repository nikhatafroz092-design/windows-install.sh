#!/bin/bash
# windows-bootstrap.sh
# Multi-stage Windows installer bootstrap for Linode (improved safety)
# Drop into /root and run or let systemd run it at boot.
set -euo pipefail
IFS=$'\n\t'

# -------------------- UDF / Environment variables expected --------------------
# Provide these via environment, exported before first boot, or fill here.
# TOKEN - Linode API token (required)
# WINDOWS_PASSWORD - Administrator password to write into autounattend
# INSTALL_WINDOWS_VERSION - "2k22" or "w11"
# AUTOLOGIN - "true" or "false"
# W11_ISO_URL - optional Windows 11 ISO URL (not required for 2k22)
# ------------------------------------------------------------------------------

# Defaults (do not overwrite if provided)
W2K22_ISO_URL='https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US'
STAGE_FILE="/etc/windows_install_stage"
LOGFILE="/var/log/windows-bootstrap.log"

# Ensure required env vars exist (fail early)
: "${TOKEN:?Please set TOKEN env var (Linode API token)}"
: "${WINDOWS_PASSWORD:?Please set WINDOWS_PASSWORD env var}"
: "${INSTALL_WINDOWS_VERSION:?Please set INSTALL_WINDOWS_VERSION env var (2k22 or w11)}"
: "${AUTOLOGIN:?Please set AUTOLOGIN env var (true/false)}"

# Persist token to a root-only file (safer to avoid editing other files)
TOKEN_FILE="/root/.linode_token"
umask 077
printf "%s\n" "$TOKEN" > "$TOKEN_FILE"
chmod 600 "$TOKEN_FILE"

# setup logging
exec > >(tee -a "$LOGFILE") 2>&1

echo "=== windows-bootstrap start: $(date -u) ==="

# stage file read/write
if [[ -f "$STAGE_FILE" ]]; then
  STAGE=$(cat "$STAGE_FILE")
else
  STAGE=1
  echo "$STAGE" > "$STAGE_FILE"
fi
echo "Current STAGE: $STAGE"

# Helper: check command
require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: required command '$1' not found"; exit 1; }
}

# wrapper for curl + basic response check (uses token file)
api_curl() {
  local method=$1 url=$2 data=${3-}
  local token
  token=$(cat "$TOKEN_FILE")
  if [[ -n "${data}" ]]; then
    resp=$(curl -sS -H "Content-Type: application/json" -H "Authorization: Bearer $token" -X "$method" -d "$data" "$url" || true)
  else
    resp=$(curl -sS -H "Authorization: Bearer $token" -X "$method" "$url" || true)
  fi
  if [[ -z "$resp" ]]; then
    echo "ERROR: empty response from $url"
    return 1
  fi
  echo "$resp"
}

# utility wait-for-device with timeout (seconds)
wait_for_dev() {
  local dev=$1 timeout=${2-120}
  local t=0
  while [[ ! -e "$dev" && $t -lt $timeout ]]; do
    sleep 2
    t=$((t+2))
  done
  if [[ ! -e "$dev" ]]; then
    echo "ERROR: device $dev did not appear within $timeout seconds"
    return 1
  fi
  return 0
}

# create fdisk script content
createfdisk() {
cat > /root/fdisk.txt <<'EOF'
n
p
1
8192
+6G
n
p
2
12591104

t
1
c
t
2
c
a
1
w
EOF
}

# create autounattend.xml for chosen Windows version
createunattend() {
  mkdir -p /root/installer
  if [[ "$INSTALL_WINDOWS_VERSION" == "2k22" ]]; then
    cat > /root/installer/autounattend.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<!-- Windows Server 2022 unattended -->
<unattend xmlns="urn:schemas-microsoft-com:unattend"
        xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
        xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <!-- trimmed/essential parts -->
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <Disk wcm:action="add">
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Order>1</Order>
              <PartitionID>2</PartitionID>
              <Format>NTFS</Format>
              <Label>System</Label>
            </ModifyPartition>
          </ModifyPartitions>
          <DiskID>0</DiskID>
          <WillWipeDisk>false</WillWipeDisk>
        </Disk>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/NAME</Key>
              <Value>Windows Server 2022 SERVERDATACENTER</Value>
            </MetaData>
          </InstallFrom>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>2</PartitionID>
          </InstallTo>
          <WillShowUI>OnError</WillShowUI>
        </OSImage>
      </ImageInstall>
      <UserData>
        <AcceptEula>true</AcceptEula>
      </UserData>
    </component>
  </settings>

  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64">
      <TimeZone>UTC</TimeZone>
    </component>
    <component name="Microsoft-Windows-Deployment">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>cmd /c bcdedit /emssettings emsport:1 emsbaudrate:115200</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>2</Order>
          <Path>cmd /c bcdedit /ems {default} on</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>3</Order>
          <Path>cmd /c bcdedit /bootems yes</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>4</Order>
          <Path>cmd /c bcdedit /set {emssettings} bootems yes</Path>
        </RunSynchronousCommand>
      </RunSynchronous>
    </component>
  </settings>

  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64">
      <AutoLogon>
        <Password>
          <Value>${WINDOWS_PASSWORD}</Value>
          <PlainText>true</PlainText>
        </Password>
        <LogonCount>2</LogonCount>
        <Username>Administrator</Username>
        <Enabled>${AUTOLOGIN}</Enabled>
      </AutoLogon>
      <UserAccounts>
        <AdministratorPassword>
          <Value>${WINDOWS_PASSWORD}</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
    </component>
  </settings>

  <cpi:offlineImage cpi:source="wim:c:/wims/install.wim#Windows Server 2022 SERVERDATACENTER" xmlns:cpi="urn:schemas-microsoft-com:cpi" />
</unattend>
EOF
  fi

  if [[ "$INSTALL_WINDOWS_VERSION" == "w11" ]]; then
    cat > /root/installer/autounattend.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<!-- Windows 11 unattended -->
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>reg add HKLM\System\Setup\LabConfig /v BypassTPMCheck /t reg_dword /d 0x00000001 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>2</Order>
          <Path>reg add HKLM\System\Setup\LabConfig /v BypassSecureBootCheck /t reg_dword /d 0x00000001 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>3</Order>
          <Path>reg add HKLM\System\Setup\LabConfig /v BypassRAMCheck /t reg_dword /d 0x00000001 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>4</Order>
          <Path>reg add HKLM\System\Setup\LabConfig /v BypassStorageCheck /t reg_dword /d 0x00000001 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>5</Order>
          <Path>reg add HKLM\System\Setup\LabConfig /v BypassCPUCheck /t reg_dword /d 0x00000001 /f</Path>
        </RunSynchronousCommand>
      </RunSynchronous>

      <DiskConfiguration>
        <Disk wcm:action="add">
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Order>1</Order>
              <PartitionID>2</PartitionID>
              <Format>NTFS</Format>
              <Label>System</Label>
            </ModifyPartition>
          </ModifyPartitions>
          <DiskID>0</DiskID>
          <WillWipeDisk>false</WillWipeDisk>
        </Disk>
      </DiskConfiguration>

      <UserData>
        <AcceptEula>true</AcceptEula>
      </UserData>

      <ImageInstall>
        <OSImage>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/NAME</Key>
              <Value>Windows 10 Pro</Value>
            </MetaData>
          </InstallFrom>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>2</PartitionID>
          </InstallTo>
        </OSImage>
      </ImageInstall>
    </component>
  </settings>

  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64">
      <AutoLogon>
        <Password>
          <Value>${WINDOWS_PASSWORD}</Value>
          <PlainText>true</PlainText>
        </Password>
        <LogonCount>3</LogonCount>
        <Username>Administrator</Username>
        <Enabled>${AUTOLOGIN}</Enabled>
      </AutoLogon>
      <UserAccounts>
        <AdministratorPassword>
          <Value>${WINDOWS_PASSWORD}</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <NetworkLocation>Work</NetworkLocation>
        <ProtectYourPC>1</ProtectYourPC>
        <SkipUserOOBE>true</SkipUserOOBE>
        <SkipMachineOOBE>true</SkipMachineOOBE>
      </OOBE>
    </component>
  </settings>
</unattend>
EOF
  fi

  chmod 600 /root/installer/autounattend.xml
  echo "Created /root/installer/autounattend.xml with mode 600"
}

# ------------------------ Stage 1 ------------------------
stage1() {
  echo "Stage1: prepare block volume and copy root fs"

  require_cmd dmidecode
  LINODE_ID=$(dmidecode -t1 | awk -F: '/Serial/ {gsub(/^[[:space:]]+/,"",$2); print $2}' || true)
  if ! [[ "$LINODE_ID" =~ ^[0-9]+$ ]]; then
    echo "Invalid LinodeID: $LINODE_ID"
    exit 1
  fi
  echo "Detected Linode ID: $LINODE_ID"

  # install minimal tools
  if ! command -v jq >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y jq wimtools genisoimage libwin-hivex-perl rsync
  fi

  # create block volume (30GB)
  echo "Creating or locating block volume via API..."
  create_resp=$(api_curl POST "https://api.linode.com/v4/volumes" "{\"label\":\"temp-$LINODE_ID\",\"size\":30,\"linode_id\":$LINODE_ID}" || true)
  VOLUME_ID=$(echo "$create_resp" | jq -r '.id // empty' || true)
  if [[ -z "$VOLUME_ID" ]]; then
    # fallback to list
    VOLUME_ID=$(api_curl GET "https://api.linode.com/v4/volumes" | jq -r ".data[] | select(.label==\"temp-$LINODE_ID\") | .id" || true)
  fi
  if [[ -z "$VOLUME_ID" ]]; then
    echo "ERROR: could not obtain volume ID"
    exit 1
  fi
  echo "Volume ID: $VOLUME_ID"

  DEVPATH="/dev/disk/by-id/scsi-0Linode_Volume_temp-$LINODE_ID"
  echo "Waiting for device $DEVPATH..."
  wait_for_dev "$DEVPATH" 120

  # get root uuid to reuse for formatting
  ROOT_UUID=$(lsblk -o UUID,MOUNTPOINT -P | awk -F'=' '/MOUNTPOINT="\/"/ {gsub(/"/,"",$2); print $2}' | sed 's/"//g' || true)
  if [[ -z "$ROOT_UUID" ]]; then
    echo "WARNING: couldn't detect root UUID; using default label"
  fi

  # format if not ext4 present
  if ! lsblk -f "$DEVPATH" | grep -q ext4; then
    echo "Formatting $DEVPATH as ext4"
    if [[ -n "$ROOT_UUID" ]]; then
      mkfs.ext4 -U "$ROOT_UUID" "$DEVPATH"
    else
      mkfs.ext4 "$DEVPATH"
    fi
  fi

  MNT="/mnt/temp-$LINODE_ID"
  mkdir -p "$MNT"
  mount "$DEVPATH" "$MNT"

  echo "Starting rsync root -> $MNT (this may take a while)..."
  rsync -aAX --delete --exclude={"/sys/","/proc/","/dev/","/tmp/","/media/","/mnt/","/run/"} / "$MNT/"

  for d in sys proc dev tmp media mnt run; do
    mkdir -p "$MNT/$d"
  done

  # remove swap entries in new fstab
  if [[ -f "$MNT/etc/fstab" ]]; then
    grep -v swap "$MNT/etc/fstab" > /tmp/fstab.new || true
    mv /tmp/fstab.new "$MNT/etc/fstab" || true
  fi

  # copy script into new root's rc.local for compatibility, but we'll persist stage file separately
  cp "$0" "$MNT/etc/rc.local" || true
  chmod +x "$MNT/etc/rc.local" || true

  # advance stage persist
  echo "2" > "$STAGE_FILE"

  # update/create BLOCK config - assemble new config using API
  echo "Updating or creating BLOCK config..."
  configs_json=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs")
  # Choose an existing config template; here we patch an existing "My (Ubuntu|Debian)" config if present
  NEW_CONFIG=$(echo "$configs_json" | jq -r '.data[] | select(.label|test("My (Ubuntu|Debian).*"))' || true)
  if [[ -z "$NEW_CONFIG" ]]; then
    # fallback: take the first config available
    NEW_CONFIG=$(echo "$configs_json" | jq -r '.data[0]' || true)
  fi
  if [[ -z "$NEW_CONFIG" ]]; then
    echo "ERROR: no config template available"
    exit 1
  fi

  # patch kernel/device fields - create minimal JSON for new config
  NEW_CONFIG=$(echo "$NEW_CONFIG" | jq --argjson vol "$VOLUME_ID" \
    '.kernel = "linode/grub2" | .devices.sda = {"volume_id": $vol} | .devices.sdb = null | .devices.sdc = null | .root_device="/dev/sda"' \
    | jq '.label = "BLOCK"' | jq 'del(.id,.created,.updated)')

  # find existing BLOCK config id
  BLOCK_CONFIG_ID=$(echo "$configs_json" | jq -r '.data[] | select(.label=="BLOCK") | .id // empty' || true)
  if [[ -z "$BLOCK_CONFIG_ID" ]]; then
    api_curl POST "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs" "$NEW_CONFIG" | jq || true
  else
    api_curl PUT "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs/$BLOCK_CONFIG_ID" "$NEW_CONFIG" | jq || true
  fi

  # reboot with BLOCK config
  echo "Rebooting instance with BLOCK config..."
  api_curl POST "https://api.linode.com/v4/linode/instances/$LINODE_ID/reboot" "{\"config_id\":$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs" | jq -r '.data[] | select(.label=="BLOCK") | .id // 0')}" || true

  echo "Stage1 complete; exiting to allow reboot."
  exit 0
}

# ------------------------ Stage 2 ------------------------
stage2() {
  echo "Stage2: delete old root disk, create raw disk for Windows"

  require_cmd dmidecode
  LINODE_ID=$(dmidecode -t1 | awk -F: '/Serial/ {gsub(/^[[:space:]]+/,"",$2); print $2}' || true)
  if ! [[ "$LINODE_ID" =~ ^[0-9]+$ ]]; then
    echo "Invalid LinodeID: $LINODE_ID"
    exit 1
  fi

  # find and delete root disk
  DISKS_JSON=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks")
  ROOT_DISK_ID=$(echo "$DISKS_JSON" | jq -r '.data[] | select(.label|test("(Ubuntu|Debian).*")) | .id // empty' || true)
  if [[ -n "$ROOT_DISK_ID" ]]; then
    echo "Deleting root disk id $ROOT_DISK_ID..."
    api_curl DELETE "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks/$ROOT_DISK_ID" || true
    # wait until gone (simple loop)
    t=0
    while [[ -n "$ROOT_DISK_ID" && $t -lt 120 ]]; do
      sleep 2
      t=$((t+2))
      DISKS_JSON=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks")
      ROOT_DISK_ID=$(echo "$DISKS_JSON" | jq -r '.data[] | select(.label|test("(Ubuntu|Debian).*")) | .id // empty' || true)
    done
  fi

  # delete swap disk if present
  SWAP_DISK_ID=$(echo "$DISKS_JSON" | jq -r '.data[] | select(.label|test("Swap")) | .id // empty' || true)
  if [[ -n "$SWAP_DISK_ID" ]]; then
    echo "Deleting swap disk id $SWAP_DISK_ID..."
    api_curl DELETE "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks/$SWAP_DISK_ID" || true
    t=0
    while [[ -n "$SWAP_DISK_ID" && $t -lt 120 ]]; do
      sleep 2
      t=$((t+2))
      DISKS_JSON=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks")
      SWAP_DISK_ID=$(echo "$DISKS_JSON" | jq -r '.data[] | select(.label|test("Swap")) | .id // empty' || true)
    done
  fi

  # compute max disk for this instance type
  LINODE_INSTANCE_TYPE=$(dmidecode -t1 | awk -F: '/Family/ {gsub(/^[[:space:]]+/,"",$2); print $2}' | sed 's/Linode.//' || true)
  if [[ -z "$LINODE_INSTANCE_TYPE" ]]; then
    echo "WARNING: could not determine instance type; using 10240MB fallback"
    NEW_DISK_SIZE=10240
  else
    NEW_DISK_SIZE=$(api_curl GET "https://api.linode.com/v4/linode/types" | jq -r ".data[] | select(.id==\"$LINODE_INSTANCE_TYPE\") | .disk // 0")
    if [[ -z "$NEW_DISK_SIZE" || "$NEW_DISK_SIZE" == "null" ]]; then
      echo "WARNING: could not get disk size for instance type; using 10240"
      NEW_DISK_SIZE=10240
    fi
  fi

  echo "Creating raw disk of size $NEW_DISK_SIZE MB"
  create_resp=$(api_curl POST "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks" "{\"label\":\"Windows\",\"filesystem\":\"raw\",\"size\":$NEW_DISK_SIZE}" || true)
  RAW_DISK_ID=$(echo "$create_resp" | jq -r '.id // empty' || true)
  if [[ -z "$RAW_DISK_ID" ]]; then
    RAW_DISK_ID=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/disks" | jq -r '.data[] | select(.label=="Windows") | .id // empty')
  fi
  if [[ -z "$RAW_DISK_ID" ]]; then
    echo "ERROR: failed to create raw disk"
    exit 1
  fi
  echo "Raw disk id: $RAW_DISK_ID"

  # patch BLOCK config to attach new raw disk to sdb
  configs_json=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs")
  BLOCK_CONFIG_ID=$(echo "$configs_json" | jq -r '.data[] | select(.label=="BLOCK") | .id // empty' || true)
  if [[ -z "$BLOCK_CONFIG_ID" ]]; then
    echo "ERROR: missing BLOCK config"
    exit 1
  fi
  NEW_CONFIG=$(echo "$configs_json" | jq -r '.data[] | select(.label=="BLOCK")' | jq --argjson disk "$RAW_DISK_ID" '.devices.sdb = {} | .devices.sdb.disk_id = $disk | .label="BLOCK" | del(.id,.created,.updated)')
  api_curl PUT "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs/$BLOCK_CONFIG_ID" "$NEW_CONFIG" | jq || true

  # advance stage
  echo "3" > "$STAGE_FILE"

  # reboot to apply
  echo "Rebooting to enter Stage 3..."
  api_curl POST "https://api.linode.com/v4/linode/instances/$LINODE_ID/reboot" || true

  exit 0
}

# ------------------------ Stage 3 ------------------------
stage3() {
  echo "Stage3: build Windows USB image on /dev/sdb and write autounattend.xml"

  require_cmd dmidecode
  LINODE_ID=$(dmidecode -t1 | awk -F: '/Serial/ {gsub(/^[[:space:]]+/,"",$2); print $2}' || true)
  if ! [[ "$LINODE_ID" =~ ^[0-9]+$ ]]; then
    echo "Invalid LinodeID: $LINODE_ID"
    exit 1
  fi

  # ensure tools
  if ! command -v wimmount >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y wimtools genisoimage libwin-hivex-perl
  fi
  if ! command -v distrobuilder >/dev/null 2>&1; then
    if ! command -v snap >/dev/null 2>&1; then
      apt-get install -y snapd
    fi
    snap install distrobuilder --classic || true
  fi

  # download ISO
  if [[ ! -f /root/windows-amd64.iso ]]; then
    if [[ "$INSTALL_WINDOWS_VERSION" == "2k22" ]]; then
      wget -q -O /root/windows-amd64.iso "$W2K22_ISO_URL"
    elif [[ "$INSTALL_WINDOWS_VERSION" == "w11" ]]; then
      if [[ -z "${W11_ISO_URL:-}" || "${W11_ISO_URL}" == "NOURL" ]]; then
        echo "ERROR: W11_ISO_URL not provided"
        exit 1
      fi
      wget -q -O /root/windows-amd64.iso "$W11_ISO_URL"
    fi
  fi

  if [[ ! -f /root/windows-amd64.iso ]]; then
    echo "ERROR: windows-amd64.iso not found after download"
    exit 1
  fi

  # create virtio-enabled ISO using distrobuilder
  if [[ ! -f /root/windows_virtio.iso ]]; then
    distrobuilder repack-windows /root/windows-amd64.iso /root/windows_virtio.iso --windows-version="$INSTALL_WINDOWS_VERSION" || { echo "ERROR: distrobuilder failed"; exit 1; }
  fi
  if [[ ! -f /root/windows_virtio.iso ]]; then
    echo "ERROR: windows_virtio.iso missing"
    exit 1
  fi

  # ensure /dev/sdb exists (the RAW disk)
  if ! wait_for_dev /dev/sdb 60; then
    echo "ERROR: /dev/sdb not present"
    exit 1
  fi

  # create partition layout if missing
  if ! lsblk /dev/sdb | grep -q sdb1; then
    fdisk /dev/sdb < /root/fdisk.txt || true
  fi

  # format partition and write Windows USB image
  mkfs.fat /dev/sdb1 || true

  # use woeusb script packaged earlier (from your original flow); here use WoeUSB variant included in repo
  # Use bundled script download if missing
  if [[ ! -f /root/woeusb.sh ]]; then
    wget -q -O /root/woeusb.sh https://github.com/WoeUSB/WoeUSB/releases/download/v5.2.4/woeusb-5.2.4.bash
    chmod +x /root/woeusb.sh || true
  fi

  /root/woeusb.sh --partition /root/windows_virtio.iso /dev/sdb1 || { echo "ERROR: woeusb failed"; exit 1; }

  # mount, copy autounattend
  mount /dev/sdb1 /mnt || true
  createunattend
  cp /root/installer/autounattend.xml /mnt || true
  sync
  umount /mnt || true

  # cleanup: remove rc.local so script does not loop
  rm -f /etc/rc.local || true

  # remove token file securely
  shred -u "$TOKEN_FILE" || rm -f "$TOKEN_FILE" || true

  # final reboot into Windows config
  configs_json=$(api_curl GET "https://api.linode.com/v4/linode/instances/$LINODE_ID/configs")
  WINDOWS_CONFIG_ID=$(echo "$configs_json" | jq -r '.data[] | select(.label=="Windows") | .id // empty' || true)
  if [[ -n "$WINDOWS_CONFIG_ID" ]]; then
    api_curl POST "https://api.linode.com/v4/linode/instances/$LINODE_ID/reboot" "{\"config_id\":$WINDOWS_CONFIG_ID}" || true
  else
    echo "ERROR: Windows config id not found; rebooting normally"
    api_curl POST "https://api.linode.com/v4/linode/instances/$LINODE_ID/reboot" || true
  fi

  # advance stage to 4 (done)
  echo "4" > "$STAGE_FILE"

  echo "Stage3 completed — Windows installer should boot. Exiting."
  exit 0
}

# ------------------------ Main dispatch ------------------------
case "$STAGE" in
  1) createfdisk; stage1 ;;
  2) stage2 ;;
  3) stage3 ;;
  4) echo "All stages complete. Nothing to do."; exit 0 ;;
  *) echo "Unknown stage: $STAGE"; exit 1 ;;
esac
