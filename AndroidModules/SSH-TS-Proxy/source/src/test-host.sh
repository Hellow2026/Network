#!/bin/bash
# Host functional test for C sshgw candidate (not Android).
set -u
B="$(cd "$(dirname "$0")" && pwd)"
T="$B/test-run"
rm -rf "$T"; mkdir -p "$T/bin" "$T/data/home" "$T/data/logs"
cp "$B/out-host/dropbear" "$B/out-host/dropbearkey" "$B/out-host/sftp-server" "$T/bin/"
cp "$B/out-host/sshgw.c-candidate" "$T/bin/sshgw"
chmod +x "$T/bin/"*
export SSH_GATEWAY_DATA="$T/data"
echo 12222 > "$T/data/port"; echo 0 > "$T/data/bind_all"
echo 1 > "$T/data/password_enabled"
printf 'testpass123' | "$T/bin/sshgw" hashpw > "$T/data/password_hash"
ssh-keygen -t ed25519 -N '' -f "$T/client" -q
ssh-keygen -t rsa -b 2048 -N '' -f "$T/client_rsa" -q
cat "$T/client.pub" "$T/client_rsa.pub" > "$T/data/authorized_keys"
chmod 600 "$T/data/"* 2>/dev/null; chmod 700 "$T/data" "$T/data/home"
PASS=0; FAIL=0
ok(){ if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "ok - $2"; else FAIL=$((FAIL+1)); echo "FAIL - $2"; fi; }

# helper subcommands
FP1=$("$T/bin/sshgw" fingerprint); echo "fp=$FP1"
[ -f "$T/data/host_key" ] && [ -f "$T/data/host_key.db" ]; ok $? "host_key + host_key.db created"
FP2=$(ssh-keygen -lf "$T/data/host_key.pub" 2>/dev/null | awk '{print $2}')
# host_key has no .pub; derive via ssh-keygen -y
ssh-keygen -y -f "$T/data/host_key" > "$T/host.pub" 2>/dev/null
FP2=$(ssh-keygen -lf "$T/host.pub" | awk '{print $2}')
[ "$FP1" = "$FP2" ]; ok $? "fingerprint matches OpenSSH host_key ($FP2)"
NORM=$(printf '```\n%s\n```' "$(cat "$T/client.pub")" | "$T/bin/sshgw" checkkey)
[ "$NORM" = "$(cat "$T/client.pub")" ]; ok $? "checkkey fence normalize"
printf 'garbage' | "$T/bin/sshgw" checkkey >/dev/null; [ $? -ne 0 ]; ok $? "checkkey rejects garbage"
KI=$("$T/bin/sshgw" keyinfo < "$T/data/authorized_keys" | wc -l)
[ "$KI" = 2 ]; ok $? "keyinfo 2 lines"
# unparseable host_key refusal
mkdir -p "$T/data2"; echo "not a key" > "$T/data2/host_key"
cp "$T/data/host_key.db" "$T/data2/host_key.db"
SSH_GATEWAY_DATA="$T/data2" "$T/bin/sshgw" fingerprint >/dev/null 2>&1; [ $? -ne 0 ]; ok $? "unparseable host_key refused despite valid .db"

"$T/bin/sshgw" > "$T/ssh.log" 2>&1 &
SUP=$!
cleanup(){ kill $SUP 2>/dev/null; }
trap cleanup EXIT
for i in $(seq 1 50); do ss -tln 2>/dev/null | grep -q ':12222 ' && break; sleep 0.2; done
ss -tln | grep ':12222 '; ok $? "listening 12222"
ss -tln | grep ':12222 ' | grep -qv '0.0.0.0:12222'; ok $? "not bind_all"
SSH="ssh -p 12222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=$T/kh -o ConnectTimeout=5 -o BatchMode=yes"
OUT=$($SSH -i "$T/client" root@127.0.0.1 'echo hello-exec; id -u' 2>/dev/null)
echo "$OUT" | grep -q hello-exec; ok $? "pubkey ed25519 exec"
OUT=$($SSH -i "$T/client_rsa" root@127.0.0.1 'echo rsa-ok' 2>/dev/null)
echo "$OUT" | grep -q rsa-ok; ok $? "pubkey rsa exec"
$SSH -i "$T/client" admin@127.0.0.1 'echo nope' >/dev/null 2>&1; [ $? -ne 0 ]; ok $? "non-root rejected"
ssh-keygen -t ed25519 -N '' -f "$T/stranger" -q
$SSH -i "$T/stranger" root@127.0.0.1 'echo nope' >/dev/null 2>&1; [ $? -ne 0 ]; ok $? "unauthorized key rejected"
OUT=$($SSH -i "$T/client" -o SendEnv=MYTESTVAR root@127.0.0.1 'echo env=$MYTESTVAR' 2>/dev/null)
MYTESTVAR=hello42 $SSH -i "$T/client" -o SendEnv=MYTESTVAR root@127.0.0.1 'echo env=$MYTESTVAR' 2>/dev/null | grep -q 'env=hello42'; ok $? "env request"
OUT=$(printf 'pty-test\n' | $SSH -tt -i "$T/client" root@127.0.0.1 'echo in-pty; tty' 2>/dev/null)
echo "$OUT" | grep -q in-pty; ok $? "pty exec"
# exit code
$SSH -i "$T/client" root@127.0.0.1 'exit 7' >/dev/null 2>&1; [ $? = 7 ]; ok $? "exit code 7"
# password + keyboard-interactive via expect
cat > "$T/pw.exp" <<EOF
set timeout 10
spawn ssh -p 12222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=$T/kh -o PreferredAuthentications=METHOD -o PubkeyAuthentication=no root@127.0.0.1 {echo pw-ok}
expect {
  -re {[Pp]assword: } { send "testpass123\r"; exp_continue }
  "pw-ok" { exit 0 }
  timeout { exit 1 }
  eof { exit 1 }
}
EOF
# placeholder replaced below per-method
for M in password keyboard-interactive; do
  sed "s/PreferredAuthentications=METHOD/PreferredAuthentications=$M/" "$T/pw.exp" > "$T/pw2.exp"
  expect "$T/pw2.exp" >/dev/null 2>&1; ok $? "$M auth"
done
# wrong password
sed 's/testpass123/wrongpass/; s/PreferredAuthentications=METHOD/PreferredAuthentications=password/' "$T/pw.exp" > "$T/pw3.exp"
expect "$T/pw3.exp" >/dev/null 2>&1; [ $? -ne 0 ]; ok $? "wrong password rejected"
# password toggle off takes effect immediately
echo 0 > "$T/data/password_enabled"
sed "s/PreferredAuthentications=METHOD/PreferredAuthentications=password/" "$T/pw.exp" > "$T/pw2.exp"
expect "$T/pw2.exp" >/dev/null 2>&1; [ $? -ne 0 ]; ok $? "password_enabled=0 immediate"
echo 1 > "$T/data/password_enabled"
# SFTP roundtrip
head -c 3000000 /dev/urandom > "$T/blob.bin"
sftp -P 12222 -i "$T/client" -o StrictHostKeyChecking=no -o UserKnownHostsFile=$T/kh -o BatchMode=yes root@127.0.0.1 > "$T/sftp.log" 2>&1 <<EOF
put $T/blob.bin $T/blob.up
get $T/blob.up $T/blob.down
mkdir $T/sftpdir
rename $T/blob.up $T/sftpdir/blob.moved
ls $T/sftpdir
EOF
cmp -s "$T/blob.bin" "$T/blob.down"; ok $? "sftp 3MB roundtrip"
[ -f "$T/sftpdir/blob.moved" ]; ok $? "sftp mkdir+rename"
# scp
scp -P 12222 -i "$T/client" -o StrictHostKeyChecking=no -o UserKnownHostsFile=$T/kh "$T/blob.bin" root@127.0.0.1:"$T/blob.scp" >/dev/null 2>&1
cmp -s "$T/blob.bin" "$T/blob.scp"; ok $? "scp upload"
# local forwarding
python3 -m http.server 18099 --directory "$T" >/dev/null 2>&1 &
HTTP=$!
$SSH -i "$T/client" -N -L 18098:127.0.0.1:18099 root@127.0.0.1 >/dev/null 2>&1 &
FWD=$!
sleep 1
curl -s --max-time 5 http://127.0.0.1:18098/client.pub | grep -q ssh-ed25519; ok $? "local -L forwarding"
kill $FWD $HTTP 2>/dev/null
# remote forwarding refused
timeout 6 $SSH -i "$T/client" -N -R 18097:127.0.0.1:18099 -o ExitOnForwardFailure=yes root@127.0.0.1 >/dev/null 2>&1
[ $? -ne 0 ]; ok $? "remote -R refused"
# agent forwarding not offered
OUT=$($SSH -A -i "$T/client" root@127.0.0.1 'echo agent=$SSH_AUTH_SOCK' 2>/dev/null)
echo "$OUT" | grep -q 'agent=$'; ok $? "agent forwarding not provided"
# session survives listen-address restart (port change via signature)
$SSH -i "$T/client" root@127.0.0.1 'sleep 6; echo survived' > "$T/surv.out" 2>/dev/null &
SESS=$!
sleep 1
echo 12223 > "$T/data/port"
for i in $(seq 1 50); do ss -tln 2>/dev/null | grep -q ':12223 ' && break; sleep 0.2; done
ss -tln | grep -q ':12223 '; ok $? "port change relisten 12223"
wait $SESS; grep -q survived "$T/surv.out"; ok $? "existing session survives relisten"
echo 12222 > "$T/data/port"; sleep 3
# final stop kills sessions
$SSH -i "$T/client" root@127.0.0.1 'sleep 30; echo should-not' > "$T/kill.out" 2>/dev/null &
SESS2=$!
sleep 1
kill $SUP; SUP=""
for i in $(seq 1 50); do kill -0 $SESS2 2>/dev/null || break; sleep 0.2; done
kill -0 $SESS2 2>/dev/null; [ $? -ne 0 ]; ok $? "supervisor stop ends sessions"
trap - EXIT
echo "--- ssh.log ---"; cat "$T/ssh.log"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
