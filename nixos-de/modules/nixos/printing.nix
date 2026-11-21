{ ... }:

# Driverless printing: no printer is named here. cups-browsed adds a queue for
# every AirPrint / IPP Everywhere printer avahi finds on the LAN and removes it
# when the printer leaves, and CUPS prints to it with the printer's own raster
# formats, so no driver and no PPD. Nothing contacts a printer at switch time.
#
# BrowseRemoteProtocols dnssd: discovery by mDNS only. The legacy CUPS browse
# protocol (UDP 631) is the path the 2024 cups-browsed remote-execution chain
# came in through, and nothing on this LAN needs it.
{
  services.printing = {
    enable = true;
    browsed.enable = true;
    browsedConf = "BrowseRemoteProtocols dnssd";
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    allowInterfaces = [ "enp12s0" ];
    openFirewall = false;
  };
  # mDNS answers arrive multicast, which conntrack cannot pair with the query.
  networking.firewall.interfaces.enp12s0.allowedUDPPorts = [ 5353 ];
}
