# 无网口电脑如何连接 RPi 4B（串口 + WiFi）

适用场景：PC 没有 RJ45 网口、拉网线不方便。本方案不需要网口，也不需要 Type-C gadget（RPi 4B 的 USB-A 口是 host-only，USB-C 口是供电口，都不适合做 device 模式）。

## 方案总览

| 通道 | 用途 | 成本 | 依赖 |
| --- | --- | --- | --- |
| **物理串口** | 看启动 log、救砖、首次配置 WiFi | 一根 USB-TTL 线（几元） | 无，OpenWRT 默认开启 |
| **WiFi** | ssh / scp / LuCI / 传升级包 | 0 | 板载 CYW43455，固件已内置 AP 配置 |

## 一、物理串口（打底通道）

### 接线

| USB-TTL 线 | RPi 4B GPIO |
| --- | --- |
| TX | GPIO15 (RX) |
| RX | GPIO14 (TX) |
| GND | GND |
| 5V | **不接**（板子用独立充电器） |

供电独立于 PC 的 USB 口，不存在 Type-C gadget 那种"电脑带不动板子"的问题。

### 参数与工具

- 波特率 `115200`，8N1，无流控
- Windows：PuTTY / MobaXterm → Serial
- Linux：`sudo minicom -D /dev/ttyUSB0 -b 115200` 或 `screen /dev/ttyUSB0 115200`
- macOS：`screen /dev/tty.usbserial-xxxx 115200`

OpenWRT 24.10 的 `target/linux/bcm27xx/image/cmdline.txt` 默认含 `console=serial0,115200`，`inittab` 含 `::askconsole:`，**插上即用，无需改固件**。

### 串口能做什么 / 不能做什么

能：内核启动 log、ubus/uci 命令行、首次配置 WiFi、救砖、看 crash dump。
不能：高效传文件（115200 ≈ 11 KB/s，30 MB 镜像约 45 分钟）。升级包要走 WiFi。

## 二、WiFi（主力通道）

固件内置 `files/etc/uci-defaults/99-wifi-apsta`，首次启动把板载 CYW43455 配成
**STA-only**（WiFi 客户端）。AP 为可选模式，默认关闭——单射频 CYW43455 无法
稳定并发 AP+STA，完整实验结论见 `docs/WIFI.md`。

| 模式 | 状态 | 说明 |
| --- | --- | --- |
| STA（默认启用） | ✅ | 加入 `/etc/wifi-sta.conf` 候选热点，`wwan` 接口 DHCP，双频自适应（优先 5 GHz） |
| AP（默认禁用） | ⚠️ 可选 | SSID `OpenWRT-RPi4B` / `12345678`，启用前必须先禁用 STA |

> **注意**：AP 信道固定为 `1`，不能设 `auto`（brcmfmac 不支持 ACS）。STA 不受
> `band='2g'` 约束（该选项只管 AP），双频路由器下 STA 会自动挂 5 GHz——实测
> 这是最稳的模式。

**STA 模式下找板子 IP**：路由器客户端列表（MAC 前缀 `DC:A6:32`），或同网段电脑上：

```bash
arp -a | grep -i DC-A6-32
```

拿到 IP 后：

```bash
ssh root@<板子IP>                          # shell（公钥免密，或密码 openwrt）
scp openwrt-*-sysupgrade.img.gz root@<板子IP>:/tmp/   # 传升级包
```

浏览器打开 `http://<板子IP>`（LuCI）或 `http://<板子IP>:7681`（Web 终端）。

STA 上行连通后板子即可上网。验证：

```sh
ifstatus wwan                          # "up" 且拿到 IP 即成功
iw dev phy0-sta0 link                  # 当前关联的热点/频段/信号
logread -f | grep wifi-sta-failover    # 看热点切换日志
```

需要临时切换到 AP-only 模式（板子发热点，电脑连 `OpenWRT-RPi4B` 后走
`192.168.1.1`）：

```sh
uci set wireless.wifista.disabled='1'
uci set wireless.default_radio0.disabled='0'
uci commit wireless && wifi reload
```

**多热点自动切换**：STA 配了多个候选热点，按优先级自动挑可见的那个连接（当前热点还在就不切，避免抖动）：

```
1|mark-test|87654321          ← 优先
2|Xiaomi_hn1001|hnzf1007.     ← 备用
```

增改热点无需重编译，编辑板子的 `/etc/wifi-sta.conf`（格式 `优先级|SSID|密码`）后重启服务：

```sh
vi /etc/wifi-sta.conf
/etc/init.d/wifi-sta-failover restart
```

## 三、首次上线流程（推荐顺序）

1. 烧录 `*-sdcard.img.gz` 到 SD 卡，插入板子，接好串口线，上电。
2. 串口终端敲回车，确认看到 `OpenWRT-RPi4B` login 提示符。
3. 等约 30 秒，PC 的 WiFi 列表出现 `OpenWRT-RPi4B`，连接（密码 `12345678`）。
4. PC 上 `ssh root@192.168.1.1`（若未注入公钥，先用串口执行 `passwd root`）。
5. 传升级包并升级：

```bash
scp openwrt-bcm27xx-bcm2711-rpi-4-sysupgrade.img.gz root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'sysupgrade -n /tmp/openwrt-bcm27xx-bcm2711-rpi-4-sysupgrade.img.gz'
```

## 四、安全提醒

- 默认 WiFi 密码 `12345678`、STA 密码 `87654321`、root 密码 `openwrt` 仅用于隔离实验环境；正式使用前请 `passwd` 改密码并修改 `/etc/config/wireless` 里的 `key`。
- AP 桥入 LAN，连上 WiFi 的设备与板子同网段，不要把该 WiFi 暴露在公网环境。
- STA 连的是你的 PC 热点 `mark-test`；若该热点关闭，AP 仍正常工作，只是没有上行网络。
