{ pkgs, ... }:

# The Brother HL-L2350DW on the LAN (mono laser, duplex unit). The queue is
# brlaser's static PPD, not IPP Everywhere: `model = "everywhere"` makes
# lpadmin build the PPD by querying the printer, so ensure-printers — and the
# switch that runs it — would fail whenever the printer is off. brlaser's PPD
# defaults to A4, hence PageSize.
#
# The printer is addressed by its mDNS name, not its DHCP lease, so avahi and
# nss-mdns resolve `.local` for cupsd. cups-browsed (on by default with avahi)
# is off: it would add a second, auto-discovered queue for the same printer.
{
  services.printing = {
    enable = true;
    drivers = [ pkgs.brlaser ];
    browsed.enable = false;
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    allowInterfaces = [ "enp12s0" ];
    openFirewall = false;
  };
  # mDNS answers arrive multicast, which conntrack cannot pair with the query.
  networking.firewall.interfaces.enp12s0.allowedUDPPorts = [ 5353 ];

  hardware.printers = {
    ensurePrinters = [
      {
        name = "Brother_HL-L2350DW";
        description = "Brother HL-L2350DW";
        deviceUri = "ipp://BRWCC6B1E089F03.local/ipp/print";
        model = "drv:///brlaser.drv/brl2350d.ppd";
        ppdOptions.PageSize = "Letter";
      }
    ];
    ensureDefaultPrinter = "Brother_HL-L2350DW";
  };
}
