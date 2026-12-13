_:

# BBR + fq, and larger socket buffers, for hosts that move bulk data over the
# sierra<->romeo MoCA link (sierra's bcachefs cold tier over NVMe/TCP, see
# nixos/romeo/nvmet.nix). That link drops a small, rate-independent fraction
# of packets; cubic reads each loss as congestion and a single stream
# collapsed to 18-210 Mbit/s there, while BBR paces by measured bandwidth and
# RTT and keeps its rate. The buffers let one stream fill the ~4 ms MoCA round
# trip at gigabit.
{
  boot = {
    kernelModules = [ "tcp_bbr" ];
    kernel.sysctl = {
      "net.core.default_qdisc" = "fq";
      "net.ipv4.tcp_congestion_control" = "bbr";
      "net.core.rmem_max" = 16777216;
      "net.core.wmem_max" = 16777216;
      "net.ipv4.tcp_rmem" = "4096 131072 16777216";
      "net.ipv4.tcp_wmem" = "4096 65536 16777216";
    };
  };
}
