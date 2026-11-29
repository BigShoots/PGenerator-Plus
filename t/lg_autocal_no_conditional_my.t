# "my $x = EXPR if COND;" is undefined behaviour in Perl: when COND is false
# the lexical may keep the value it had on a previous call. In the AutoCal
# workers that can leak a reading from an earlier anchor into the next one
# (committed_state_polish's best pair reading did exactly this). Keep the
# workers free of the construct.
use strict;
use warnings;
use FindBin qw($Bin);
use Test::More;
my $decl=qr/^\s*my\s*(?:\([^)]*\)|[\$\@%]\w+)\s*=[^;]*?(?:\s|\))(?:if|unless)\s*\(.*\)\s*;\s*(?:#.*)?$/;
for my $rel (qw(usr/bin/meter_lg_autocal.pl usr/bin/meter_lg_3d_autocal.pl)) {
 my $f="$Bin/../$rel";
 open(my $fh,'<',$f) or die "$f: $!";
 my @hits;
 while(my $line=<$fh>) { push @hits,"$.: $line" if($line=~$decl); }
 close $fh;
 is(scalar(@hits),0,"$rel has no conditional my declarations") or diag(join("",@hits));
}
# Self-check of the pattern.
like('  my $a=f($b) if(ref($b) eq "HASH");',$decl,'pattern catches my ... if');
unlike('  my $a=(ref($b) eq "HASH") ? f($b) : undef;',$decl,'pattern ignores a plain ternary');
unlike('  $a=f($b) if(ref($b) eq "HASH");',$decl,'pattern ignores assignment to an existing variable');
done_testing();
