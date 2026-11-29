#!/usr/bin/perl
# The daemon ran its root helper as "sudo -E" under a NOPASSWD:SETENV rule,
# so the unprivileged pgenerator user could start it with any environment
# (PERL5OPT, PERL5LIB, LD_PRELOAD, ...) and become root. The request now
# travels on stdin (--pg-cmd-stdin), the shipped rule drops SETENV, and the
# helper keeps reading PG_CMD so old and new code/sudoers combinations that
# an OTA or a partial deploy can produce never lose root access.
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use MIME::Base64;
use Test::More;

my $root="$Bin/..";
my $tmp=tempdir(CLEANUP=>1);
sub slurp { my $f=shift; local $/; open(my $h,'<',$f) or die "$f: $!"; my $c=<$h>; close $h; return $c; }

# ---- sudoers ----
my $sudoers=slurp("$root/etc/sudo/sudoers.d/PGenerator");
like($sudoers,qr/^pgenerator ALL = \(root\) NOPASSWD: PGENERATOR_CMD$/m,'helper rule present');
unlike($sudoers,qr/SETENV/,'no SETENV anywhere in the shipped rules');
like($sudoers,qr/^Cmnd_Alias PGENERATOR_CMD = \/usr\/bin\/PGenerator_cmd\.pl$/m,'helper alias still allows its argument (--pg-cmd-stdin)');

# ---- no caller uses sudo -E or passes PG_CMD through the environment ----
my @hits;
for my $f (glob("$root/usr/share/PGenerator/*.pm"),glob("$root/usr/bin/*"),glob("$root/usr/sbin/*")) {
 next if(!-f $f || -B $f);
 my $c=slurp($f);
 while($c=~/^(.*(?:sudo -E\b|PG_CMD=\\?"\$|\$pg_cmd_env=\\?"\@).*)$/mg) {
  my $line=$1;
  next if($line=~/^\s*#/);
  push @hits,"$f: $line";
 }
}
is(scalar(@hits),0,'no "sudo -E" / PG_CMD= callers left') or diag(join("\n",@hits));

# ---- helper request decoding (the real block from PGenerator_cmd.pl) ----
my $helper=slurp("$root/usr/bin/PGenerator_cmd.pl");
my ($block)=$helper=~/^(my \@pg_cmd_words=\(\);.*?^for\(\@pg_cmd_words\) \{[^\n]*\n)/ms;
ok($block,'decoding block found') or BAIL_OUT('no decoding block');
my $decoder="$tmp/decoder.pl";
open(my $d,'>',$decoder) or die;
print $d "use MIME::Base64;\n\$pg_cmd_env='PG_CMD';\n$block\nprint join('|',map { s/\\n/\\\\n/gr } \@ARGV);\nmy \$rest=<STDIN>; print defined(\$rest) && length(\$rest) ? '|STDIN-LEFT' : '';\n";
close $d;

# The daemon side: build the exact shell fragment and run it with the
# helper replaced by the decoder (same argv, same stdin).
{ local $SIG{__WARN__}=sub {}; do "$root/usr/share/PGenerator/variables.pm"; do "$root/usr/share/PGenerator/command.pm"; die $@ if $@; }
ok(defined &main::pg_root_helper_shell,'pg_root_helper_shell defined');
our $sudo_cmd;
like($sudo_cmd,qr/\Asudo \/usr\/bin\/PGenerator_cmd\.pl --pg-cmd-stdin\z/,'sudo command has no -E and asks for stdin');
my @hostile=("SET_PGENERATOR_CONF","name","it's \$(id) `id` ; reboot");
my $frag=main::pg_root_helper_shell(15,@hostile);
like($frag,qr/\Aprintf '%s\\n' '[A-Za-z0-9+\/= ]+' \| timeout 15 sudo /,'only base64 text sits inside the quotes');
unlike($frag,qr/PG_CMD|-E\b/,'no environment hand-off');
(my $local=$frag)=~s/\Q$sudo_cmd\E\z/perl "$decoder" --pg-cmd-stdin/;
$local=~s/timeout 15 //;   # not needed for the local round trip
my $out=`$local` // "";
is($out,join('|',@hostile),'arguments arrive intact through the stdin hand-off');

# Legacy caller (older daemon code under the older SETENV rule): PG_CMD env.
{
 local $ENV{PG_CMD}=join(" ",map { encode_base64($_,"") } ("REBOOT"));
 my $legacy=`perl "$decoder" </dev/null`;
 is($legacy,'REBOOT','PG_CMD in the environment is still understood');
}
# Without the flag the helper never reads stdin (no hang on a terminal).
{
 local $ENV{PG_CMD}="";
 my $plain=`echo UkVCT09U | perl "$decoder"`;
 is($plain,'|STDIN-LEFT','stdin is ignored unless --pg-cmd-stdin is given');
}

# ---- migration for other copies of the rule ----
my $mig="$root/usr/share/PGenerator/update-migrations.d/2.14.5-sudoers-drop-setenv.sh";
ok(-f $mig,'migration present');
my $m=slurp($mig);
like($m,qr/visudo_bin" -c -q -f "\$tmp"/,'migration validates with visudo before replacing');
like($m,qr/\nexit 0\n\z/,'migration never fails the update');
SKIP: {
 skip 'sh not available',1 unless `sh -c 'echo ok' 2>/dev/null`=~/ok/;
 system("sh","-n",$mig);
 is($?,0,'migration parses');
}

done_testing();
