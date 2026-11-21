{ ... }:

# Driverless printing: no printer is named here. CUPS finds every AirPrint /
# IPP Everywhere printer avahi sees on the LAN, print dialogs list them, and
# the first job to one makes a temporary queue whose PPD CUPS builds from the
# printer's own IPP attributes, converting each job to a raster format the
# printer takes (PWG raster or URF). No driver, nothing contacted at switch
# time.
#
# cups-browsed stays OFF. Its queues are implicitclass clusters whose PPD hands
# the backend raw PDF, and the backend passed it on unconverted: the Brother
# HL-L2350DW, which takes no PDF, cancelled every job with
# document-format-error. It would also open the legacy CUPS browse protocol.
{
  services.printing = {
    enable = true;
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
}
