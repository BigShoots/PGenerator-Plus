use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;

# A simulated-meter read (port 99) with a CCSS selected used to sit on
# "reading" forever: meter_session.sh blanks CCSS/refresh/USB id for the
# simulator before writing /tmp/meter_session.config, but the WebUI built its
# expected config with them filled in, so the two never matched and startup
# timed out. Both sides must agree on which fields the simulator drops.

sub slurp { my $p=shift; open(my $f,'<',$p) or die "$p: $!"; local $/; my $c=<$f>; close($f); $c=~s/\r//g; return $c; }

my $session=slurp("$Bin/../usr/bin/meter_session.sh");
my $webui=slurp("$Bin/../usr/share/PGenerator/webui.pm");

my ($sim_block)=$session=~/^(if \[\[ "\$METER_PORT" == "99" \]\]; then\n.*?^fi)$/ms;
ok($sim_block,'meter_session.sh has the simulated-meter (port 99) block');
my %session_blanks=map { $_ => 1 } ($sim_block||'')=~/^\s*([A-Z_]+)=""\s*$/mg;
for my $var (qw(CCSS_FILE REFRESH_RATE METER_USB_ID)) {
 ok($session_blanks{$var},"meter_session.sh blanks $var for the simulator");
}
my %field_for=(CCSS_FILE=>'ccss_file',REFRESH_RATE=>'refresh_rate',METER_USB_ID=>'measurement_meter_usb_id');
for my $var (sort keys %session_blanks) {
 ok(exists $field_for{$var},"$var blanked by meter_session.sh is mirrored by the WebUI test map")
  or diag("meter_session.sh now blanks $var for port 99; blank the matching WebUI field too");
}

my $inherit=index($webui,'$measurement_meter_port=$live_port if(');
my $want=index($webui,'my $want_config="$display_type|$ccss_file|$refresh_rate|');
ok($inherit>0 && $want>$inherit,'meter read path inherits the live port before building want_config');
my $region=substr($webui,$inherit,$want-$inherit);
my ($webui_block)=$region=~/^( if\(&webui_meter_port_is_simulated\(\$measurement_meter_port\)\) \{\n.*?^ \})$/ms;
ok($webui_block,'WebUI normalizes the simulated port after inheritance and before want_config');

# Run the production block against a request carrying a CCSS, refresh rate and
# USB id, then compare the WebUI's expected config with the one the session
# would write after its own port-99 blanking.
sub webui_meter_port_is_simulated { my $p=shift; return (defined($p) && $p eq '99') ? 1 : 0; }
for my $case (['99',1],['3',0]) {
 my ($port,$simulated)=@$case;
 my $measurement_meter_port=$port;
 my $ccss_file='/usr/share/PGenerator/ccss/LG_C2_(WRGB_OLED)_-_JETI_1501_HiRes_2nm.ccss';
 my $refresh_rate='120.00';
 my $measurement_meter_usb_id='0765:5020';
 eval($webui_block||''); die $@ if $@;
 my $want_config=join('|','l',$ccss_file,$refresh_rate,'0',$port,'0','off',$measurement_meter_usb_id,'1931_2','local');
 my %s=(CCSS_FILE=>'/usr/share/PGenerator/ccss/LG_C2_(WRGB_OLED)_-_JETI_1501_HiRes_2nm.ccss',REFRESH_RATE=>'120.00',METER_USB_ID=>'0765:5020');
 if($port eq '99') { $s{$_}='' for keys %session_blanks; }
 my $session_config=join('|','l',$s{CCSS_FILE},$s{REFRESH_RATE},'0',$port,'0','off',$s{METER_USB_ID},'1931_2','local');
 is($want_config,$session_config,"port $port: WebUI expected config matches what meter_session.sh writes");
 if(!$simulated) {
  is($ccss_file,$s{CCSS_FILE},'a real meter keeps its CCSS');
 }
}

done_testing();
