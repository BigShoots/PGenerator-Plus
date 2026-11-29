#!/usr/bin/perl
# Dolby Vision display peak from the EDID: PGEdidDolby.pm parses the Dolby
# Vision VSVDB (versions 0, 1, 2), /api/capabilities reports it as dv_vsvdb,
# and the DV card offers its peak/black as Max/Min Luma (replacing only the
# factory 1000 / 0.005 when DV is picked). The UI behaviour itself is run in
# t/js/dv_edid_display_peak.js.
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;
use JSON::PP ();

my $dir="$Bin/../usr/share/PGenerator";
unshift @INC,$dir;
require PGEdidDolby;

sub read_file {
 open my $fh,'<',$_[0] or die "$_[0]: $!";
 local $/;
 return <$fh>;
}

# Wrap a VSVDB payload (bytes after the OUI) in a 256-byte EDID: base block
# plus one CTA-861 extension holding only that data block.
sub edid_with_vsvdb {
 my @payload=@_;
 my @base=(0x00,0xff,0xff,0xff,0xff,0xff,0xff,0x00,(0) x 120);
 my @block=((7 << 5) | (1+3+@payload),0x01,0x46,0xd0,0x00,@payload);
 my @ext=(0x02,0x03,4+@block,0x00,@block);
 push @ext,(0) x (128-@ext);
 return pack("C*",@base,@ext);
}

# LG OLED65C2: VSVDB v2, Standard + Low-Latency.
my $c2=PGEdidDolby::dolby_vsvdb_from_edid(edid_with_vsvdb(0x48,0x0a,0x7e,0x86,0x60,0x76,0x94));
ok($c2,'LG C2 block found');
is($c2->{version},2,'version 2');
is($c2->{max_pq},3030,'max PQ 2055 + 65 * 15');
is($c2->{max_nits},896,'peak 896 cd/m2');
is($c2->{min_pq},20,'min PQ 20');
cmp_ok(abs($c2->{min_nits}-0.000637),'<',0.000001,'black about 0.0006 cd/m2');
is($c2->{interface},'Standard + Low-Latency','both transports');
is($c2->{standard},1,'standard DV declared');
is($c2->{low_latency},1,'low latency declared');

# Version 1 (7-byte form): max 100 + 50 * (byte1 >> 1), min (byte2 >> 1 / 127)^2.
my $v1=PGEdidDolby::dolby_vsvdb_parse([0x20 | 0x02,(14 << 1),(10 << 1) | 1,0x01,0,0,0]);
is($v1->{version},1,'v1 parsed');
is($v1->{max_nits},800,'v1 peak 100 + 50 * 14');
cmp_ok(abs($v1->{min_nits}-(10/127)**2),'<',1e-9,'v1 black');
is($v1->{low_latency},1,'v1 low latency bit');
is($v1->{colorimetry},'P3-D65','v1 colorimetry bit');

# Version 0: 12-bit PQ split over bytes 13..15.
my @v0=(0x00,(0) x 16);
$v0[13]=(0x1 << 4) | 0xb;   # min low nibble 1, max low nibble 0xb
$v0[14]=0x01;               # min 0x011
$v0[15]=0xbd;               # max 0xbdb
$v0[16]=0x20;               # DM 2.0
my $p0=PGEdidDolby::dolby_vsvdb_parse(\@v0);
is($p0->{version},0,'v0 parsed');
is($p0->{max_pq},0xbdb,'v0 max PQ');
is($p0->{min_pq},0x011,'v0 min PQ');
is($p0->{dm_version},'2.0','v0 DM version');
is($p0->{interface},'Standard','v0 is standard only');

is(PGEdidDolby::dolby_vsvdb_parse([0x40])->{error},'short','a truncated v2 block reports short');
ok(!defined(PGEdidDolby::dolby_vsvdb_from_edid("")),'no EDID: no block');
ok(!defined(PGEdidDolby::dolby_vsvdb_from_edid(substr(edid_with_vsvdb(0x48),0,128))),'base block only: no block');
my $plain=edid_with_vsvdb(0x48,0x0a,0x7e,0x86,0x60,0x76,0x94);
substr($plain,128+4+2,1)="\x47";   # break the OUI
ok(!defined(PGEdidDolby::dolby_vsvdb_from_edid($plain)),'another vendor block is not read as Dolby');

my $json=JSON::PP::decode_json(PGEdidDolby::dolby_vsvdb_json($c2));
is($json->{max_nits},896,'JSON peak');
cmp_ok(abs($json->{min_nits}-0.000637),'<',0.000001,'JSON black');
is($json->{interface},'Standard + Low-Latency','JSON interface');
is($json->{low_latency},1,'JSON low latency');
is(PGEdidDolby::dolby_vsvdb_json(undef),'null','no block: null');

# /api/capabilities reports it from the raw EDID.
my $webui=read_file("$dir/webui.pm");
like($webui,qr/^use PGEdidDolby \(\);/m,'webui.pm loads PGEdidDolby');
like($webui,qr/\$dv_vsvdb=PGEdidDolby::dolby_vsvdb_from_edid\(\$raw_edid\);/,'capabilities parse the raw EDID');
like($webui,qr/"dv_vsvdb\\":"\.PGEdidDolby::dolby_vsvdb_json\(\$dv_vsvdb\)/,'capabilities emit dv_vsvdb');

# The UI behaviour runs in Node.
SKIP: {
 my $node=`sh -c 'command -v node || command -v nodejs' 2>/dev/null`;
 chomp $node;
 skip 'Node is not installed',2 if(!$node);
 my $out=`"$node" "$Bin/js/dv_edid_display_peak.js" 2>&1`;
 is($?,0,'DV display peak UI behaviour') or diag $out;
 like($out,qr/^PASS dv edid display peak/m,'factory swap, kept user values, warnings and button exercised');
}

done_testing();
