package PGLutFineTune;

# Fine tuning of a 3D LUT that is already on the TV. A set of colours is
# measured through the LUT, and the errors are turned into a small change to
# the LUT itself. Nothing from the original profiling run is needed, so any
# saved LUT can be tuned.
#
# SDR: the change is worked out in linear drive light at each measured colour
#      and spread over the cube by distance.
# HDR10: LG panels take a plain 3x3 matrix, so the matrix is read back out of
#      the LUT and corrected as a whole. The result is still a pure matrix.
#
# Greys are never changed: they belong to the greyscale calibration.

use strict;
use warnings;
use Exporter qw(import);
use PGMath qw(delta_e_2000_xyz matrix3_inverse matrix3_multiply
 matrix3_vector_multiply xyz_to_lab);

our @EXPORT_OK=qw(fit_gamut_matrix fit_drive_matrix sdr_correction
 apply_sdr_correction hdr_matrix_update matrix_lut_values sample_lut
 score_readings solve_linear);

sub _clamp { my ($v,$lo,$hi)=@_; return $v < $lo ? $lo : ($v > $hi ? $hi : $v); }

# Gaussian elimination with partial pivoting. Returns undef when singular.
sub solve_linear {
 my ($a,$b)=@_;
 my $n=scalar(@{$b});
 my @m=map { [ @{$a->[$_]},$b->[$_] ] } (0..$n-1);
 for my $c (0..$n-1) {
  my $p=$c;
  for my $r ($c+1..$n-1) { $p=$r if(abs($m[$r][$c]) > abs($m[$p][$c])); }
  return undef if(abs($m[$p][$c]) < 1e-15);
  @m[$c,$p]=@m[$p,$c];
  for my $r (0..$n-1) {
   next if($r == $c);
   my $f=$m[$r][$c]/$m[$c][$c];
   next if($f == 0);
   $m[$r][$_]-=$f*$m[$c][$_] for($c..$n);
  }
 }
 return [ map { $m[$_][$n]/$m[$_][$_] } (0..$n-1) ];
}

# Payload values run R fastest, then G, then B; 12-bit codes.
sub _payload_index { my ($n,$r,$g,$b)=@_; return 3*($r+$n*($g+$n*$b)); }

# Trilinear LUT output (0..1) for a signal triplet (0..1).
sub sample_lut {
 my ($u16,$n,$s)=@_;
 my (@i,@f);
 for my $c (0..2) {
  my $x=_clamp($s->[$c],0,1)*($n-1);
  my $k=int($x); $k=$n-2 if($k > $n-2);
  $i[$c]=$k; $f[$c]=$x-$k;
 }
 my @o=(0,0,0);
 for my $dr (0,1) { for my $dg (0,1) { for my $db (0,1) {
  my $w=($dr ? $f[0] : 1-$f[0])*($dg ? $f[1] : 1-$f[1])*($db ? $f[2] : 1-$f[2]);
  next if($w == 0);
  my $at=_payload_index($n,$i[0]+$dr,$i[1]+$dg,$i[2]+$db);
  $o[$_]+=$w*$u16->[$at+$_]/4095 for(0..2);
 }}}
 return \@o;
}

# Average Delta E 2000 of measured colours against their targets.
sub score_readings {
 my ($rows,$white)=@_;
 my ($sum,$n,$max)=(0,0,0);
 foreach my $row (@{$rows}) {
  my $de=delta_e_2000_xyz($row->{measured},$row->{target},$white);
  return undef if(!defined($de));
  $row->{delta_e_2000}=$de;
  $sum+=$de; $n++;
  $max=$de if($de > $max);
 }
 return undef if(!$n);
 return {mean=>$sum/$n,max=>$max,count=>$n};
}

# XYZ produced per unit of linear drive, fitted from the tuning reads.
# rows: {drive=>[linear r,g,b], measured=>[X,Y,Z]}
sub fit_drive_matrix {
 my ($rows)=@_;
 my @ata=map { [0,0,0] } (0..2);
 my @atb=map { [0,0,0] } (0..2);
 foreach my $row (@{$rows}) {
  my $y=$row->{measured}[1];
  next if(!$y || $y <= 0);
  my $w=1/($y*$y);
  for my $i (0..2) {
   $ata[$i][$_]+=$w*$row->{drive}[$i]*$row->{drive}[$_] for(0..2);
   $atb[$i][$_]+=$w*$row->{drive}[$i]*$row->{measured}[$_] for(0..2);
  }
 }
 my @p;
 for my $k (0..2) {
  my $x=solve_linear(\@ata,[ map { $atb[$_][$k] } (0..2) ]);
  return undef if(!$x);
  $p[$k]=$x;
 }
 # Every channel has to add light, or the fit is not describing a display.
 foreach my $c (0..2) { return undef if($p[1][$c] <= 0); }
 return \@p;
}

# rows: {signal=>[0..1], drive=>[linear], measured=>XYZ, target=>XYZ}
sub sdr_correction {
 my ($rows,$gain)=@_;
 my $p=fit_drive_matrix($rows) or return undef;
 my $inv=matrix3_inverse($p) or return undef;
 my @points;
 foreach my $row (@{$rows}) {
  my $y=$row->{target}[1];
  my $peak=0;
  foreach my $v (@{$row->{signal}}) { $peak=$v if($v > $peak); }
  next if(!$y || $y <= 0 || $peak <= 0);
  my $need=matrix3_vector_multiply($inv,[ map { $row->{target}[$_]-$row->{measured}[$_] } (0..2) ]);
  push @points,{ chroma=>[ map { $_/$peak } @{$row->{signal}} ], level=>$peak,
   per_y=>[ map { $gain*$_/$y } @{$need} ] };
 }
 return undef if(@points < 6);
 return {points=>\@points};
}

# Change in linear drive for a signal triplet whose target luminance is $y.
# Closer measured colours count more; "closer" is mostly the mix of the
# colour and only partly its brightness. Neutral counts as a measured colour
# with no error, so the change fades to nothing toward grey.
sub _sdr_delta {
 my ($corr,$s,$y,$limit)=@_;
 my $peak=$s->[0]; $peak=$s->[1] if($s->[1] > $peak); $peak=$s->[2] if($s->[2] > $peak);
 return [0,0,0] if($peak <= 0);
 my @c=map { $_/$peak } @{$s};
 my $dn=(1-$c[0])**2+(1-$c[1])**2+(1-$c[2])**2;
 my $sw=1/($dn*$dn+1e-8);
 my @acc=(0,0,0);
 foreach my $p (@{$corr->{points}}) {
  my $q=0.3*($p->{level}-$peak)**2;
  $q+=($p->{chroma}[$_]-$c[$_])**2 for(0..2);
  my $w=1/($q*$q+1e-8);
  $sw+=$w;
  $acc[$_]+=$w*$p->{per_y}[$_] for(0..2);
 }
 return [ map { _clamp($_/$sw*$y,-$limit,$limit) } @acc ];
}

# Returns new 12-bit values for a cube of $n points per side.
# order is "r_fastest" (TV payload) or "r_slowest" (.cube working order).
# target_y->(r,g,b) gives the target luminance in cd/m2 for a signal triplet.
sub apply_sdr_correction {
 my ($u16,$n,$order,$corr,$gexp,$target_y,$neutral_span)=@_;
 my @out=@{$u16};
 my $d=$n-1;
 $neutral_span||=0;
 for my $a (0..$d) { for my $g (0..$d) { for my $c (0..$d) {
  my ($r,$b)=($order eq "r_fastest") ? ($c,$a) : ($a,$c);
  my ($hi,$lo)=($r,$r);
  foreach my $v ($g,$b) { $hi=$v if($v > $hi); $lo=$v if($v < $lo); }
  next if($hi-$lo <= $neutral_span);
  my $at=3*($c+$n*($g+$n*$a));
  my @s=($r/$d,$g/$d,$b/$d);
  my @lin=map { ($u16->[$at+$_]/4095)**$gexp } (0..2);
  my $top=$lin[0]; $top=$lin[1] if($lin[1] > $top); $top=$lin[2] if($lin[2] > $top);
  my $delta=_sdr_delta($corr,\@s,$target_y->(@s),0.15*$top);
  for my $k (0..2) {
   next if($delta->[$k] == 0);
   $out[$at+$k]=int(_clamp($lin[$k]+$delta->[$k],0,1)**(1/$gexp)*4095+0.5);
  }
 }}}
 return \@out;
}

# Read the 3x3 matrix back out of an HDR10 LUT. Returns undef unless the LUT
# really is one white-preserving matrix in a plain power gamma.
sub fit_gamut_matrix {
 my ($u16,$n)=@_;
 my $d=$n-1;
 my $best;
 foreach my $gexp (2.2,2.4) {
  my @m;
  my $ok=1;
  for my $k (0..2) {
   my @ata=map { [0,0,0] } (0..2);
   my @atb=(0,0,0);
   for(my $b=0;$b<$n;$b+=2) { for(my $g=0;$g<$n;$g+=2) { for(my $r=0;$r<$n;$r+=2) {
    my $v=$u16->[_payload_index($n,$r,$g,$b)+$k]/4095;
    next if($v < 0.05 || $v > 0.995);
    my @x=map { ($_/$d)**$gexp } ($r,$g,$b);
    my $y=$v**$gexp;
    for my $i (0..2) { $ata[$i][$_]+=$x[$i]*$x[$_] for(0..2); $atb[$i]+=$x[$i]*$y; }
   }}}
   my $row=solve_linear(\@ata,\@atb);
   if(!$row) { $ok=0; last; }
   push @m,$row;
  }
  next if(!$ok);
  my ($sum,$count)=(0,0);
  my $again=matrix_lut_values(\@m,$gexp,$n,"r_fastest",$u16,0);
  for(my $i=0;$i<@{$u16};$i+=7) { $sum+=($again->[$i]-$u16->[$i])**2; $count++; }
  my $rms=sqrt($sum/$count);
  $best={matrix=>\@m,gexp=>$gexp,rms_codes=>$rms} if(!$best || $rms < $best->{rms_codes});
 }
 return undef if(!$best || $best->{rms_codes} > 6);
 foreach my $row (@{$best->{matrix}}) {
  my $total=$row->[0]+$row->[1]+$row->[2];
  return undef if(abs($total-1) > 0.02);
  $_/=$total foreach(@{$row});
 }
 return $best;
}

# A matrix LUT. Greys (and their direct neighbours when the platform guards
# them) keep the values of the LUT being tuned, or pass through unchanged.
sub matrix_lut_values {
 my ($m,$gexp,$n,$order,$source,$neutral_span)=@_;
 my $d=$n-1;
 my @lin=map { ($_/$d)**$gexp } (0..$d);
 my @out;
 $neutral_span||=0;
 for my $a (0..$d) { for my $g (0..$d) { for my $c (0..$d) {
  my ($r,$b)=($order eq "r_fastest") ? ($c,$a) : ($a,$c);
  my ($hi,$lo)=($r,$r);
  foreach my $v ($g,$b) { $hi=$v if($v > $hi); $lo=$v if($v < $lo); }
  if($hi-$lo <= $neutral_span) {
   if($source) { my $at=3*($c+$n*($g+$n*$a)); push @out,@{$source}[$at..$at+2]; }
   else { push @out,map { int($_/$d*4095+0.5) } ($r,$g,$b); }
   next;
  }
  foreach my $row (@{$m}) {
   my $v=$row->[0]*$lin[$r]+$row->[1]*$lin[$g]+$row->[2]*$lin[$b];
   push @out,int(_clamp($v,0,1)**(1/$gexp)*4095+0.5);
  }
 }}}
 return \@out;
}

# One correction of the HDR10 matrix. Every row keeps its sum, so greys do not
# move. Solved for the smallest colour error the eye would see (Lab, with
# strong colours counting less), brightness counting for less than hue.
# rows: {measured=>XYZ, target=>XYZ}; target_matrix is container RGB -> XYZ.
sub hdr_matrix_update {
 my ($m,$target_matrix,$rows,$white,$gain)=@_;
 my $inv_m=matrix3_inverse($m) or return undef;
 my $inv_t=matrix3_inverse($target_matrix) or return undef;
 my $native=matrix3_multiply($target_matrix,$inv_m);
 my @unknown=([0,1],[0,2],[1,0],[1,2],[2,0],[2,1]);
 my @ata=map { [(0)x6] } (0..5);
 my @atb=(0)x6;
 foreach my $row (@{$rows}) {
  my $t=$row->{target};
  my $x=matrix3_vector_multiply($inv_t,$t);
  my $lab_t=xyz_to_lab($t,$white);
  my $lab_m=xyz_to_lab($row->{measured},$white);
  return undef if(!$lab_t || !$lab_m || !$x);
  my @scale=(0.3,(1/(1+0.045*sqrt($lab_t->[1]**2+$lab_t->[2]**2)))x2);
  my @jac;
  for my $c (0..2) {
   my @near=@{$t};
   my $step=($t->[$c] > 0 ? $t->[$c] : $t->[1])*0.001;
   return undef if(!$step);
   $near[$c]+=$step;
   my $lab=xyz_to_lab(\@near,$white);
   $jac[$_][$c]=$scale[$_]*($lab->[$_]-$lab_t->[$_])/$step for(0..2);
  }
  my $per_drive=matrix3_multiply(\@jac,$native);
  for my $k (0..2) {
   my @a=map { $per_drive->[$k][$_->[0]]*($x->[$_->[1]]-$x->[$_->[0]]) } @unknown;
   my $e=$scale[$k]*($lab_t->[$k]-$lab_m->[$k]);
   for my $i (0..5) { $ata[$i][$_]+=$a[$i]*$a[$_] for(0..5); $atb[$i]+=$a[$i]*$e; }
  }
 }
 my $q=solve_linear(\@ata,\@atb) or return undef;
 my $largest=0;
 foreach my $v (@{$q}) { $largest=abs($v) if(abs($v) > $largest); }
 # A real correction is a few percent. Hold back anything far larger.
 my $scale=$gain*($largest > 0.3 ? 0.3/$largest : 1);
 my @new=map { [ @{$_} ] } @{$m};
 for my $i (0..5) {
  my ($r,$c)=@{$unknown[$i]};
  $new[$r][$c]+=$scale*$q->[$i];
  $new[$r][$r]-=$scale*$q->[$i];
 }
 return \@new;
}

1;
