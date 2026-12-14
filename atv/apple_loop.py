import json, time, os

LOG = '/tmp/apple_cap.log'
CMDS = '/tmp/apple_cmds.txt'
STOP = '/tmp/apple_stop'


def send(c):
    try:
        with open(CMDS, 'a') as f:
            f.write(json.dumps(c) + '\n')
    except Exception:
        pass


def lines():
    try:
        return open(LOG).read().splitlines()
    except Exception:
        return []


def stop():
    return os.path.exists(STOP)


n = 0
while not stop():
    n += 1
    start = len(lines())
    send({"cmd": "scan", "ms": 4000})
    peer = None
    t0 = time.time()
    while time.time() - t0 < 9 and not stop():
        time.sleep(0.35)
        for ln in lines()[start:]:
            try:
                ev = json.loads(ln)
            except Exception:
                continue
            if ev.get('ev') == 'peers':
                hid = [i for i in ev.get('items', []) if i.get('hid')]
                if hid:
                    peer = max(hid, key=lambda i: i['rssi'])
        if peer:
            break
    if stop():
        break
    if not peer:
        print('[%d] 无广播，重试' % n, flush=True)
        time.sleep(0.4)
        continue
    print('[%d] 配对 %s %s dBm' % (n, peer['addr'], peer['rssi']), flush=True)
    send({"cmd": "pair", "addr": peer['addr'],
          "addr_type": peer.get('addr_type', 'random'), "name": "Apple TV 遥控器"})
    t0 = time.time()
    while time.time() - t0 < 40 and not stop():
        time.sleep(0.3)
        tail = lines()[start:]
        if any('配对成功' in l for l in tail):
            # 连接已建立：保持，直到断开或用户结束
            t1 = time.time()
            while time.time() - t1 < 45 and not stop():
                time.sleep(0.5)
                recent = lines()[start:][-2:]
                if any('disconnected' in l for l in recent):
                    break
            break
        if any('"ev":"error"' in l for l in tail[-3:]):
            print('    失败', flush=True)
            break
    time.sleep(0.8)
