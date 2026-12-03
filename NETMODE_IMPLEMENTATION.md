# MTK WED × Netmode 實作交接規格

## 交付與基線

- 以 [luci-app-mtk-wed main 的 2.1.1-1](https://github.com/z21100644/luci-app-mtk-wed/tree/c47687cf375c71543a6f64456dc53dd35f542ba0) 為基線，在獨立工作分支交付可審查差異、可操作預覽及測試結果。保留既有 MT7981／MT7986／MT7987／MT7988、PPE、WED、MLO、CPU、連接埠與無線監測。此階段只用隔離環境及合成資料。
- Carbon 安裝、設定、明暗模式及線上更新由原版主題獨立管理。套件使用 LuCI 選單和樣式入口，並可在其他主題使用。Carbon 簡潔模式可透過主題的選單自訂功能釘選 Netmode。[Carbon 原始專案](https://github.com/mrjoechen/luci-theme-carbon)
- 以「介面說明」對話中的上網模式截圖和互動原型作為需求參考。保留 Apache-2.0，以自身程式碼與 OpenWrt 公開介面重新實作。上游 GPL Netmode 只作功能背景，禁止移入其程式碼、CSS、圖示或翻譯。截圖包含的實際裝置或地址不得放進測試、產品預設或預覽。[原對話](chatgpt-conversation://6b118bff-f368-83ec-befa-80608d1e6e82)

## 介面與權限

| 區塊 | 互動與資料 |
| --- | --- |
| 入口 | LuCI「網路 → 上網模式」。保留 `admin/status/mtk_wed` 與 `status.js`，以 LuCI 路由產生「MediaTek SoC 概覽」連結。 |
| 目前狀態 | 顯示裝置型號、主機名稱、LAN 管理位址、WAN IPv4、WAN／橋接狀態及重新整理時間。WAN IPv6 可於適用時附列。狀態取自 live ubus；候選模式與目前生效模式各自標示。有疑義顯示無法辨識。 |
| 模式卡 | AP 模式、DHCP 路由、PPPoE 撥號各一張卡。三卡橫排，窄螢幕依空間換行。支援鍵盤操作、可見焦點和可讀狀態。 |
| 設定 | LAN IP、連續 IPv4 子網路遮罩、PPPoE 帳號與密碼。AP 留空 IP 時由上游 DHCP 取得管理位址，停用遮罩欄位。AP 手填 IP 及路由模式均須有效遮罩；拒絕網路、廣播、保留、相互重疊的位址。PPPoE 帳密只在 PPPoE 模式啟用；保留現有有效配對或整組換新，密碼顯示切換僅作用於本次輸入。 |
| 動作 | 「儲存」在目前分頁暫存有效草稿；「儲存並套用」先顯示舊／新模式、管理位址及暫時斷線提示；「重設」捨棄草稿並讀取生效狀態。套用前顯示一次性確認碼，供管理 IP 改變後重新登入使用。套用後需明確保留或復原。AP 自動取址時可從上游 DHCP 租約找新位址。 |
| 視覺 | 目前狀態、模式卡、四欄設定與操作列對應原型，沿用套件 Design Tokens，跟隨 LuCI／Carbon 明暗切換。獨立外部 CSS，容器名稱空間隔離，所有介面字串走 LuCI i18n，交付繁中翻譯。 |

- 使用獨立 `luci.mtk_netmode` RPC 與 ACL。既有 `luci.mtk_wed` RPC/ACL 介面要回歸相容。查詢、驗證和異動分權；變更要求寫入權限與 rpcd 驗證的 LuCI 工作階段。避免新增通用 UCI 或命令執行權限。
- 符合 strict CSP。使用外部資源、DOM API 與事件監聽，動態文字保持為文字節點。前後端均不輸出已儲存的 PPPoE 憑證，新的憑證不放 URL、瀏覽器持久儲存、預覽、日誌或命令參數。錯誤訊息採可翻譯代碼。

## 拓撲及模式轉換

| 情境 | 判斷與落盤要求 |
| --- | --- |
| 辨識 | 以 UCI interface、device、DHCP section、firewall zone／forwarding 及 netifd 狀態互證。解析 WAN 的底層 device，PPPoE 虛擬 L3 裝置只用於顯示。從受信任的 LAN／WAN zone 關係取得候選，識別名稱可自訂的唯一 WAN、主 LAN 及 bridge；多候選、LAN 管理界面不明、legacy switch 拓撲或 WAN 可能共用 LAN 外部裝置時停止變更。 |
| DHCP／PPPoE | 使用原 WAN 裝置與 WAN zone，保留路由規則、VLAN 標籤、IPv6 設定與 flow-offload 選項。確認原拓撲具作用中的 IPv4 NAT、LAN→WAN forwarding 及 LAN DHCP；DHCP 改用自動位址。PPPoE 寫入所選憑證，既有 MTU、服務名稱及其他選項維持。 |
| AP | 只將從未共用的未標記實體上行埠加入已辨識的 LAN bridge，新成員沿用 LAN 防火牆政策。解除 WAN 三層綁定與其明確關聯的 WAN IPv6；在該 LAN 關閉本機 DHCPv4、DHCPv6、RA 與 NDP 服務。保留現有 firewall zone、規則與 PPE/WED 設定。以最小 UCI 記錄保存返回路由模式所需的原始裝置、LAN 位址和管理用 IPv6/DHCP 選項。 |
| AP 返回路由 | 移除本次加入的埠，恢復已記錄的 WAN／WAN IPv6 綁定與管理用 DHCP/RA 選項，再套用目標路由模式與 LAN IPv4；比對 AP 記錄與實際拓撲，禁止覆蓋切換後的衝突改動。外部建立的 AP 若缺少可靠反向對應，維持唯讀。 |
| VLAN／guest | DHCP↔PPPoE 可沿用同一個標籤裝置；AP 首版拒絕 VLAN-filtered LAN、上行標籤、共用 trunk、非獨立埠及不明成員關係。guest 的 bridge、VLAN、DHCP、firewall 與無線綁定保留；如 guest 與目標實體上行或 LAN bridge 有無法隔離的依賴，拒絕 AP。 |
| Multi-WAN／IPv6 | 多個路由 WAN、多候選 zone、mwan3／PBR 或不明 WAN6 綁定至少停止影響該拓撲的切換。有明確 WAN6 關聯時，路由模式保持設定，AP 暫停且可逆。保留 LAN 前綴及其他區段 IPv6；避免額外啟用 PPP 自動 WAN6 並產生第二個 IPv6 路由器。 |

## UCI 交易與競態

1. 唯讀預檢回傳拓撲摘要、可用模式及修訂值。套用重新讀取並核對 UCI 檔案／必要政策與 live 裝置，拒絕過期草稿、任何不能唯一判定的變更和正在進行的 UCI 交易。使用 allowlist 產生逐欄異動，無異動則直接回覆。
2. 套用使用 rpcd 的私人 UCI 工作階段與原生 120 秒回滾。在套用前，以 root 專用的 `/etc/mtk-netmode/pending.json` 持久保存受影響檔案的原始內容、此次交易的預期值及 rpcd／開機識別。獨立的 procd 監控在逾時、rpcd 重啟或重新開機後接手復原。原生回滾可用時優先使用；若原生交易已消失，逐一比對原值或此次交易留下的值，在持有相同的 UCI 檔案鎖並再次比對後復原。偵測到外部變更時保留快照及互鎖，回報復原無法驗證。
3. 進入 AP 前，以 nftables bridge output 規則攔截本機送至上行埠的 DHCPv4／DHCPv6 回覆及 IPv6 RA，讓上游 DHCP 與橋接轉送繼續通過。AP 生效後維持該規則，返回路由模式或復原時等到確認上行已脫離 bridge、服務完成重載才移除。套件依賴 `kmod-nft-bridge`。
4. Netmode、PPE／WED 的設定及 WED 自動復原共用 settings lock。待確認或復原期間，持久交易記錄維持互鎖。完成前核對 UCI、netifd 實際裝置與 bridge 成員，重新載入 dnsmasq／odhcpd 與 fw4，確認 fw4 狀態已更新、LAN／WAN zone 綁定符合預期，並在路由模式確認實際的 NAT、軟體及硬體 flow offload 規則。
5. 明確區分等待連線、待確認、已確認、已復原、忙碌、過期和復原無法驗證。僅擁有寫入權限的已登入使用者持有效確認碼才可操作該筆交易。憑證、確認碼與私人工作階段 ID 必須限制在相應的回應、記憶體或 root 專屬狀態。不可透過管理位址任意導向。 [OpenWrt rpcd UCI 交易介面](https://github.com/openwrt/rpcd/blob/master/uci.c)

## 測試矩陣與驗收

| 測試組 | 驗收 |
| --- | --- |
| LuCI／權限／輸入 | 路徑、讀寫與未授權分開測；清除、暫存、重新整理、驗證、確認／復原及重連流程；網段重疊、保留位址、不連續遮罩、憑證缺漏或含特殊字元由後端驗證。狀態與錯誤無憑證。 |
| 瀏覽器 | 以與正式頁面相同的畫面程式預覽，資料與套用操作由模擬層提供。測明暗、繁中、桌機／手機、鍵盤、PPE/SoC 入口及 strict CSP。 |
| 常見模式 | DHCP↔PPPoE、DHCP／PPPoE→AP 靜態或 DHCP 取址、AP→DHCP／PPPoE，驗證實際寫入與重返原 bridge、DHCP、IPv6 設定。 |
| 拓撲 | 自訂 WAN、bridge 與 section 名稱、PPPoE 底層、WAN6 靜態／動態、VLAN、guest、multi-WAN、非 DSA／不明映射。變更須保留不相干的原始資料；防護案例需零寫入。 |
| 失敗與並行 | 預檢後設定漂移、同時套用、WAN 掉線、管理位址變更、逾時、reload 失敗、回滾後原值、未授權的確認碼、PPE/WED 設定與 WED 自動復原互鎖、fw4 重載失敗、rpcd／裝置重啟。 |
| 回歸與封裝 | 執行現有前端、後端及封裝／PO／jsmin 閘門，新增目標模式與交易測試。整合驗收須另覆蓋相容 OpenWrt／ImmortalWrt（有／無 Carbon）及 MT7981／MT7986／MT7987／MT7988 的管理與加速行為。未跑項目在結果中逐項標示。 |

交付以規格、獨立分支或可匯入的 Git 變更、測試記錄、可開啟的離線互動預覽為準。實機與預設分支均在本次審查範圍之外。

## 原生 OpenWrt VM 驗收

2026-12-04（Asia/Taipei）。以實作提交 `66c6203` 封裝測試用 `.ipk`，透過 `opkg` 安裝到隔離的 OpenWrt 24.10.7 x86/64（`r29197-ab4c7d6af7`）QEMU VM。另一台 VM 提供 DHCP 與 PPPoE，WAN 測試網段與管理入口均限制在本機。 [OpenWrt 映像](https://downloads.openwrt.org/releases/24.10.7/targets/x86/64/)

| 驗收項目 | 實測結果 |
| --- | --- |
| 套件安裝與 Carbon 共存 | `luci-app-mtk-wed 2.1.1-1` 在原版 LuCI 可獨立使用，`luci.mtk_wed` 與 `luci.mtk_netmode` 均已註冊。加裝 Carbon `1.2.1-r1` 後，確認繁中介面會跟著 Carbon 切換明暗，MediaTek SoC 入口可開啟既有頁面。 |
| DHCP → PPPoE → DHCP | 測試上游完成 PAP 驗證，`pppoe-wan` 取得 `198.51.100.100` 並確認成功；切回 DHCP 後，`eth1` 取得 `192.0.2.116` 並確認成功。 |
| DHCP → AP → DHCP | AP 將 `eth1` 加入 `br-lan`，停用本機 LAN 的 DHCPv4、DHCPv6、RA 與 NDP，由上游 DHCP 發出管理位址 `192.0.2.115`。切回 DHCP 時，WAN 取得租約後曾回報服務仍在重載，稍後重試確認成功，`eth1` 退出橋接。 |
| 120 秒原生回滾 | 從 DHCP 套用至 AP 後保持未確認，期間只讀取原生 UCI 檔案與運行狀態。第 **121.05 秒**的取樣顯示 `/etc/config/network`、`/etc/config/dhcp`、`/etc/config/firewall` 的 SHA-256 均已回到切換前的值。隨後驗證 LAN 恢復 `192.168.1.1`、WAN 恢復 DHCP、`eth1` 退出橋接，且 fw4 重新載入 IPv4 NAT 規則。 |

Carbon 原有首頁會對 VM 中未安裝的 `nlbwmon` 發出查詢警告，Netmode 頁面在此次瀏覽器驗收中運作正常。 [Carbon 發行版本](https://github.com/mrjoechen/luci-theme-carbon/releases/tag/v1.2.1)

上述 x86/64 VM 基線以外，AP 靜態管理位址、VLAN、guest、multi-WAN、IPv6 邊界等案例另有隔離試件測試。

### Draft PR #3 修正後重驗

2026-12-04（Asia/Taipei）。以修正後的套件重新封裝安裝在同一組隔離 VM，確認 procd 監控隨套件啟用。測試套件 SHA-256 為 `94a769ab97e1fb6f05a296ef44b40ad58741da4d3ce9e7ff85fbbfaaabc078ef`。

| 驗收項目 | 實測結果 |
| --- | --- |
| rpcd 重啟 | DHCP → AP 待確認時重啟 rpcd，程序 PID 與 UCI ubus 物件識別均改變。全程由監控自行復原，約 **8.8 秒**後確認三份 UCI 檔案的 SHA-256 與原值相同，LAN 位址、WAN DHCP、bridge 成員與 fw4 NAT 均還原，狀態為 `rolled_back`。 |
| AP 的 DHCP／RA 時序 | 監測 bridge 成員與 nftables 規則，共 212 筆取樣。規則先安裝，`eth1` 才進入 `br-lan`。切回 DHCP 路由後，`eth1` 先離開 bridge，驗證完成才移除規則。AP 待確認和已確認各從 DUT 送出三種封包各 3 個，DHCPv4、DHCPv6、RA 的丟棄計數各增加 3，上游抓到 0 個。直接從測試埠送出的對照封包 3 個都能抓到；AP 管理介面同時正常取得上游 DHCP 租約 `192.0.2.115`。 |
| 120 秒逾時 | DHCP → AP 保持待確認，期間只讀取原生狀態，未呼叫 Netmode RPC。自開始套用起第 **122.62 秒**取樣，三份 UCI 檔案的 SHA-256 均等於切換前。隨後確認 LAN 回到 `192.168.1.1`，WAN 取得 DHCP 租約，`eth1` 已退出 bridge，fw4 的 IPv4 NAT 恢復，防護規則與待復原記錄已清除，狀態為 `rolled_back`。 |

回歸測試通過 ShellCheck、dash（116 項）、OpenWrt BusyBox ash（112 項）、前端（16 項）、封裝／strict CSP／翻譯（40 項）及 Netmode（59 項斷言）。GitHub Actions 新增 Netmode 閘門，涵蓋 AP 防護失敗、原生交易遺失、外部 UCI 變更及 fw4 硬體 offload 狀態。WED 自動復原測試確認互鎖期間維持設定檔與復原記錄，交易結束後可繼續復原。

### 整機重啟與模擬斷電重驗

2026-12-04（Asia/Taipei）。以 Draft PR #3 提交 `8388c07` 的套件，在同版本的隔離 OpenWrt 24.10.7 x86/64 QEMU VM 磁碟副本上重驗。兩次均從 DHCP 路由切換到 AP 並維持待確認，確認 AP 已取得上游 DHCP 租約後再觸發故障。

| 情境 | 實測結果 |
| --- | --- |
| 正常整機重啟 | 剩餘 112 秒時從 OpenWrt 執行 `reboot`。QEMU 程序維持原 PID，來賓 boot ID 改變。自觸發到完成驗證約 **38.65 秒**。 |
| 模擬突然斷電 | 剩餘 113 秒時以 `SIGKILL` 終止 QEMU，來賓未執行關機程序。以同一個虛擬磁碟重新啟動後，核心記錄 ext4 完成日誌復原，來賓 boot ID 改變。自觸發到完成驗證約 **29.95 秒**。 |

兩次開機初期均讀到舊 boot ID 的待確認記錄與 AP 候選設定。PPE flow offload 和 WED 設定請求均被互鎖擋下。透過 `getStatus` 查詢合成的 WED 復原試件時回報 `saving: true`，試件的原始備份與待復原內容保持完整。

procd 監控自行完成 Netmode 回滾。兩次的 `network`、`dhcp`、`firewall` 檔案 SHA-256 都等於切換前，LAN 回到 `192.168.1.1`，WAN 重新取得 DHCP 租約，`eth1` 已退出 LAN bridge。fw4 的 LAN／WAN zone、IPv4 NAT 及軟體 flowtable `ft` 也已恢復，AP 防護與待確認記錄清除，Netmode 回報 `rolled_back`。此時 PPE／WED 設定請求已可進入輸入驗證，接續的 `getStatus` 也能完成 WED 試件的復原並清除記錄。

x86/64 VM 覆蓋軟體 flow offload、PPE／WED 共用互鎖與 WED 復原流程。ImmortalWrt、MediaTek 硬體加速及實機斷電仍列為待驗項目。
