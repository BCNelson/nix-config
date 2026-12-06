# Mainline 7.3 for the H96 MAX M9: nixpkgs' kernel plus boot2deb's rk3576-fixes
# series and the board DTS, which is not upstream.
#
# Called with a pkgs whose build platform is x86_64 (see default.nix): compiling a
# kernel under binfmt emulation takes hours, and the box itself (4 GB RAM, 32 GB
# eMMC) should never build one.
{ lib, linux_7_3, buildPackages, sources }:
let
  inherit (lib.kernel) yes module;

  # series/rk3576-fixes.toml, in its apply order. The series declares
  # applies_to_kernel ">=7.3, <7.4"; moving to 7.4 (4K60) means re-checking it.
  fixes = [
    "rk3576/kernel/100-pmdomain-rockchip-rk3576-gpu-regulator.patch"
    "rk3576/kernel/101-arm64-dts-rk3576-gpu-power-domain-label.patch"
    "rk3576/kernel/102-arm64-dts-rk3576-cpu-caches.patch"
    "rk3576/kernel/111-arm64-dts-rk3576-gpio-aliases.patch"
    "rk3576/kernel/103-asoc-rockchip-sai-reapply-routing-on-resume.patch"
    "rk3576/kernel/104-media-rkvdec-vdpu383-read-cache.patch"
    "rk3576/kernel/105-media-rkvdec-map-rcb-sram-through-dma-api.patch"
    "media-accel/kernel/083-rkvdec-bound-sps-rps-tables.patch"
    "rk3576/kernel/108-media-rkvdec-guard-null-context-in-irq-handler.patch"
    "rk3576/kernel/109-media-rkvdec-vdpu383-powerup-warmup.patch"
  ];

  # The board DTS goes into the tree as a patch, so the kernel's own dtbs target
  # builds it against rk3576.dtsi as patched above (it needs 101's pd_gpu label).
  # The Makefile hunk is generated against this kernel's own Makefile rather than
  # hand-written, so it cannot drift from the source it applies to. The NPU
  # variant of the DTS is left out: nothing in userspace drives the NPU yet.
  dtsPatch = buildPackages.runCommand "h96-max-m9-dts.patch" { } ''
    dir=arch/arm64/boot/dts/rockchip
    mkdir -p a/$dir b/$dir
    tar -xf ${linux_7_3.src} --strip-components=1 -C a --wildcards "*/$dir/Makefile"
    cp a/$dir/Makefile b/$dir/Makefile
    echo 'dtb-$(CONFIG_ARCH_ROCKCHIP) += rk3576-h96-max-m9.dtb' >> b/$dir/Makefile
    cp ${sources.boot2deb}/devices/h96-max-m9/dts/rk3576-h96-max-m9.dts b/$dir/
    diff -Nru a b > $out || [ $? -eq 1 ]
  '';
  # Every arm64 platform but ours. With autoModules off (below) this is what
  # keeps the build to this SoC: most of arm64's defconfig is drivers that
  # default on only `if ARCH_<vendor>`.
  otherPlatforms = [
    "ARCH_ACTIONS" "ARCH_AIROHA" "ARCH_SUNXI" "ARCH_ALPINE" "ARCH_APPLE" "ARCH_ARTPEC"
    "ARCH_ASPEED" "ARCH_AXIADO" "ARCH_BCM2835" "ARCH_BCM_IPROC" "ARCH_BCMBCA"
    "ARCH_BRCMSTB" "ARCH_BERLIN" "ARCH_BITMAIN" "ARCH_BLAIZE" "ARCH_BST" "ARCH_CIX"
    "ARCH_EXYNOS" "ARCH_K3" "ARCH_LG1K" "ARCH_HISI" "ARCH_KEEMBAY" "ARCH_MEDIATEK"
    "ARCH_MESON" "ARCH_LAN969X" "ARCH_SPARX5" "ARCH_MMP" "ARCH_MVEBU" "ARCH_LAYERSCAPE"
    "ARCH_MXC" "ARCH_S32" "ARCH_MA35" "ARCH_NPCM" "ARCH_PENSANDO" "ARCH_QCOM"
    "ARCH_REALTEK" "ARCH_RENESAS" "ARCH_SEATTLE" "ARCH_INTEL_SOCFPGA" "ARCH_SOPHGO"
    "ARCH_STM32" "ARCH_SYNQUACER" "ARCH_TEGRA" "ARCH_TESLA_FSD" "ARCH_SPRD"
    "ARCH_THUNDER" "ARCH_THUNDER2" "ARCH_UNIPHIER" "ARCH_VEXPRESS" "ARCH_VISCONTI"
    "ARCH_XGENE" "ARCH_ZYNQMP"
  ];

  # Cut after timing a build of the trimmed config (186 CPU-min of compiles,
  # 2026-12-04): together these were ~33% of it. Each was checked with
  # olddefconfig not to take anything the board uses with it.
  notOnThisBox = [
    # No PCIe or SATA on this board (the DTS: "No PCIe or SATA. This PHY carries
    # the SuperSpeed lane of usb_drd1"). Takes PCIe GPUs, NICs, Wi-Fi, NVMe,
    # InfiniBand and SATA/SCSI HBAs with it: ~20% on its own.
    "PCI"
    # GPU drivers other than panfrost and rockchipdrm.
    "DRM_NOUVEAU" "DRM_POWERVR" "DRM_ETNAVIV" "DRM_LIMA" "DRM_MSM" "DRM_TEGRA" "DRM_V3D"
    "DRM_VC4" "DRM_PANTHOR" "DRM_AMDGPU" "DRM_RADEON" "DRM_AST" "DRM_MGAG200"
    "DRM_HISI_HIBMC" "DRM_IMX" "DRM_MEDIATEK" "DRM_SUN4I" "DRM_MESON" "DRM_EXYNOS"
    "DRM_ARMADA" "DRM_KOMEDA" "DRM_MALI_DISPLAY" "DRM_HDLCD" "DRM_XE" "DRM_I915"
    # In-tree Wi-Fi drivers, USB dongles included: ours is the out-of-tree aic8800.
    # cfg80211 and mac80211 are not under WLAN and stay.
    "WLAN"
    # Network filesystems: no NAS mounts on this box.
    "NFS_FS" "NFSD" "CIFS" "CEPH_FS" "9P_FS" "AFS_FS" "SMB_SERVER"
    # Device-tree only; raw flash (the board is eMMC only).
    "ACPI" "MTD"
  ]
  # Ethernet vendors other than STMicro (the GMAC). USB Ethernet adapters are
  # under drivers/net/usb, not these, and stay.
  ++ map (v: "NET_VENDOR_${v}") [
    "3COM" "ADAPTEC" "AGERE" "ALACRITECH" "ALTEON" "AMAZON" "AMD" "AQUANTIA" "ARC"
    "ATHEROS" "BROADCOM" "CADENCE" "CAVIUM" "CHELSIO" "CISCO" "DEC" "DLINK" "EMULEX"
    "ENGLEDER" "EZCHIP" "FREESCALE" "FUNGIBLE" "GOOGLE" "HISILICON" "HUAWEI" "INTEL"
    "LITEX" "MARVELL" "MELLANOX" "META" "MICREL" "MICROCHIP" "MICROSEMI" "MICROSOFT"
    "MYRI" "NI" "NATSEMI" "NETERION" "NETRONOME" "NVIDIA" "OKI" "PACKET_ENGINES"
    "PENSANDO" "QLOGIC" "QUALCOMM" "RDC" "REALTEK" "RENESAS" "ROCKER" "SAMSUNG" "SEEQ"
    "SILAN" "SIS" "SOLARFLARE" "SMSC" "SOCIONEXT" "SUN" "SYNOPSYS" "TEHUTI" "TI"
    "VERTEXCOM" "VIA" "WANGXUN" "WIZNET" "XILINX"
  ];
in
linux_7_3.override {
  # nixpkgs' generic kernel answers `m` to every driver Kconfig offers, for every
  # arm64 board: ~an hour to cross-compile, nearly all of it for hardware this box
  # will never see. Without autoModules the base is arm64's own defconfig, plus
  # nixpkgs' common-config (what NixOS itself needs), plus the lists below. Moderate
  # rather than minimal on purpose: generic subsystems stay as defconfig and
  # common-config have them, so a missing USB gadget or filesystem doesn't mean a
  # rebuild.
  autoModules = false;
  # common-config names many drivers (force-feedback HID, Xen, Tegra XHCI...)
  # whose parents are now off; those are "unused option" errors by default. The
  # trade is that an option of *ours* that can't be honoured is only a warning
  # too, so the result is checked: see the kernel-config check in default.nix.
  ignoreConfigErrors = true;

  kernelPatches =
    linux_7_3.kernelPatches
    ++ map (p: { name = baseNameOf p; patch = "${sources.patches}/${p}"; }) fixes
    ++ [
      { name = "h96-max-m9-dts"; patch = dtsPatch; }
      # Ours. vb2 never waits on the fences an importer leaves on an exported
      # buffer, so with zero-copy video (decoder dma-buf straight to KWin) the
      # decoder overwrote frames the GPU was still sampling: torn, out-of-order
      # playback in mpv and GStreamer alike, from correct decoder output.
      # Verified on tango 2026-12-05 by swapping the rebuilt module in live.
      # Not upstream; drop once vb2 gains implicit-sync support.
      {
        name = "media-videobuf2-dma-contig-implicit-sync";
        patch = ./patches/media-videobuf2-dma-contig-implicit-sync.patch;
      }
      # Ours. AV1 on the VDPU383, which mainline rkvdec drives for H.264 and
      # HEVC only; ported from Rockchip MPP's vdpu383 HAL. 8-bit for now, no
      # film grain. 180/188 8-bit conformance vectors bit-exact against dav1d
      # on tango (2026-12-05). Also fixes rkvdec's image-format bookkeeping,
      # without which Chromium's V4L2 AV1 decoder gets its frame controls
      # dropped. docs/rk3576-av1.md has the gaps, the test tooling and the
      # out-of-tree dev loop.
      # Not upstream; drop once rkvdec gains VDPU383 AV1.
      {
        name = "media-rkvdec-vdpu383-av1";
        patch = ./patches/media-rkvdec-vdpu383-av1.patch;
      }
    ];

  # boot2deb's fragments/soc/rk3576.config + fragments/device/h96-max-m9.config,
  # on top of nixpkgs' generic aarch64 config. The fragments say `=y` throughout,
  # but several parents are modules in a distro config (STMMAC_ETH, DRM...), so a
  # `y` child can't be honoured -- Debian's merge silently demotes them, and
  # nixpkgs' generate-config refuses instead. So: everything the root filesystem
  # needs (PMIC rails, eMMC host, block layer) is built in, parents included, so
  # the initrd needs no board modules; the rest only has to exist, as modules.
  # mkForce because the generic config already sets some of these.
  structuredExtraConfig = lib.genAttrs (otherPlatforms ++ notOnThisBox) (_: lib.mkForce lib.kernel.no)
    // lib.mapAttrs (_: lib.mkForce) {
    # What the Debian image loads on this box that defconfig may not: the
    # Bluetooth UART HCI (hciattach), uhid (BlueZ's HID-over-GATT, i.e. the
    # remote), uinput (Bigscreen's CEC/gamepad input handler), the sound cards'
    # glue, and the PMIC's power key.
    BT = module;
    BT_HCIUART = module;
    BT_HCIUART_H4 = yes;
    BT_HIDP = module;
    BT_RFCOMM = module;
    BT_BNEP = module;
    UHID = module;
    INPUT_UINPUT = module;
    INPUT_JOYDEV = module;
    INPUT_RK805_PWRKEY = module;
    CFG80211 = module;
    SND_SOC_ROCKCHIP_SAI = module;
    SND_SOC_ROCKCHIP_SPDIF = module;
    SND_SOC_HDMI_CODEC = module;
    SND_SOC_SPDIF = module;
    SND_SIMPLE_CARD = module;
    PHY_ROCKCHIP_SAMSUNG_HDPTX = module;
    ROCKCHIP_DW_HDMI_QP = yes; # bool, part of rockchipdrm
    # AF_ALG (BlueZ), systemd's default qdisc, LED triggers, extcon.
    CRYPTO_USER_API_HASH = module;
    CRYPTO_USER_API_SKCIPHER = module;
    NET_SCH_FQ_CODEL = module;
    LEDS_TRIGGER_ACTIVITY = module;
    LEDS_TRIGGER_HEARTBEAT = module;
    LEDS_TRIGGER_DEFAULT_ON = module;
    EXTCON_GPIO = module;

    # PMIC (RK806 over SPI), its regulators and clocks: the eMMC's rails.
    SPI_ROCKCHIP = yes;
    MFD_RK8XX_SPI = yes;
    REGULATOR_RK808 = yes;
    COMMON_CLK_RK808 = yes;
    # eMMC (HS400-ES on the dwcmshc SDHCI).
    MMC = yes;
    # MMC_BLOCK `depends on RPMB || !RPMB`, so it can be no more built-in than RPMB.
    RPMB = yes;
    MMC_BLOCK = yes;
    MMC_SDHCI = yes;
    MMC_SDHCI_PLTFM = yes;
    MMC_SDHCI_OF_DWCMSHC = yes;
    # SDIO (the Wi-Fi), ethernet, USB PHYs.
    MMC_DW_ROCKCHIP = module;
    DWMAC_ROCKCHIP = module;
    PHY_ROCKCHIP_NANENG_COMBO_PHY = module;
    PHY_ROCKCHIP_USBDP = module;
    # Display, GPU, HDMI CEC.
    DRM_ROCKCHIP = module;
    ROCKCHIP_VOP2 = yes; # bool, part of rockchipdrm
    DRM_PANFROST = module;
    DRM_DW_HDMI_QP_CEC = yes; # bool
    MEDIA_CEC_RC = yes; # bool
    # VDPU383 stateless decoder (H.264/HEVC, and AV1 with the patch above).
    VIDEO_ROCKCHIP_VDEC = module;
    NVMEM_ROCKCHIP_OTP = module;
    ROCKCHIP_THERMAL = module;
    ROCKCHIP_SARADC = module;
    # `reboot loader` / `reboot ums` back into U-Boot's rockusb/ums.
    SYSCON_REBOOT_MODE = module;
    # IR receiver.
    LIRC = yes; # bool
    RC_DECODERS = yes; # bool
    IR_NEC_DECODER = module;
    IR_GPIO_CIR = module;

    # Netfilter for the NixOS firewall and Tailscale. nixpkgs' iptables is the
    # nft backend, so the xtables matches the firewall uses run through
    # NFT_COMPAT and need NF_TABLES under them. With autoModules off nothing
    # pulled these in, and firewall.service failed at first boot with
    # "Failed to initialize nft: Protocol not supported".
    NF_TABLES = module;
    NF_TABLES_INET = yes;
    NF_TABLES_IPV4 = yes;
    NF_TABLES_IPV6 = yes;
    NFT_COMPAT = module;
    NFT_CT = module;
    NFT_LOG = module;
    NFT_LIMIT = module;
    NFT_NAT = module;
    NFT_MASQ = module;
    NFT_REJECT = module;
    NFT_FIB_INET = module;
    NFT_FIB_IPV4 = module;
    NFT_FIB_IPV6 = module;
    NF_NAT = module;
    # The IP*_NF_{FILTER,NAT,MANGLE,RAW} tables below depend on the legacy
    # xtables backend (IP_NF_IPTABLES_LEGACY), which is off, so Kconfig drops
    # them. That's fine: iptables-nft builds those tables in nf_tables. They
    # stay listed only because removing them would change the kernel's
    # derivation for no difference in the built config.
    IP_NF_FILTER = module;
    IP6_NF_FILTER = module;
    IP_NF_NAT = module;
    IP_NF_MANGLE = module;
    IP6_NF_MANGLE = module;
    IP_NF_RAW = module;
    IP6_NF_RAW = module;
    IP_NF_TARGET_REJECT = module;
    IP6_NF_TARGET_REJECT = module;
    IP_NF_TARGET_MASQUERADE = module;
    # The firewall's reverse-path check (checkReversePath).
    IP_NF_MATCH_RPFILTER = module;
    IP6_NF_MATCH_RPFILTER = module;
    NETFILTER_XT_TARGET_LOG = module;
    NETFILTER_XT_MATCH_PKTTYPE = module;
    NETFILTER_XT_MATCH_LIMIT = module;
    NETFILTER_XT_MATCH_ADDRTYPE = module;
    NETFILTER_XT_MATCH_COMMENT = module;
    NETFILTER_XT_MATCH_MULTIPORT = module;
    NETFILTER_XT_MARK = module;
    NETFILTER_XT_CONNMARK = module;
    NETFILTER_XT_NAT = module;
    NETFILTER_XT_TARGET_MASQUERADE = module;
  };
}
