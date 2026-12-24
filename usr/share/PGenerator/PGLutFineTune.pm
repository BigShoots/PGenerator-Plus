package PGLutFineTune;

# Fine tuning of a 3D LUT that is already on the TV. A set of colours is
# measured through the LUT, and the errors are turned into a small change to
# the LUT itself. Nothing from the original profiling run is needed, so any
# saved LUT can be tuned.
#
# Both signals work out the change in linear drive light at each measured
# colour and spread it over the cube.
# SDR: spread by distance from the measured colours.
# HDR10: the colours are measured at several brightness levels, because a
#      panel with a white subpixel loses more colour light the brighter it
#      gets. The change is interpolated along hue, saturation and level, which
#      keeps every ramp of the LUT smooth. The hues halfway between the six
#      main ones are measured too, because skin, sky and foliage lie there.
#
# A row with a weight below 1 is corrected by that much less (0 leaves the
# colour as it is).
#
# Greys are never changed: they belong to the greyscale calibration. Some TVs
# mix the points right next to grey into the greys themselves. There the changes
# of the three points around each grey add up to nothing, so the greys stay put
# while pale colours, which lie between those points at low light, still move.

use strict;
use warnings;
use Exporter qw(import);
use PGMath qw(delta_e_2000_xyz matrix3_inverse matrix3_vector_multiply);

our @EXPORT_OK=qw(fit_drive_matrix fit_response row_response balance_grey_neighbours sdr_correction apply_sdr_correction
 hdr_correction apply_hdr_correction hdr_colour_position sample_lut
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

# Average Delta E 2000 of measured colours against their targets. A row read
# in an earlier round is judged against the white of that round.
sub score_readings {
 my ($rows,$white)=@_;
 my ($sum,$n,$max)=(0,0,0);
 foreach my $row (@{$rows}) {
  my $de=delta_e_2000_xyz($row->{measured},$row->{target},$row->{white}||$white);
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

# The response at each brightness level. A panel gives less colour light per unit
# of drive the brighter it gets, so one response for all levels asks for too
# much at the dim end and too little at the bright end. Used when every level has
# enough colours of its own, otherwise all rows share one.
sub fit_response {
 my ($rows)=@_;
 my $all=fit_drive_matrix($rows) or return undef;
 my %group;
 foreach my $row (@{$rows}) {
  return {all=>$all} if(!defined($row->{level}));
  push @{$group{$row->{level}}},$row;
 }
 my %level;
 foreach my $l (keys %group) {
  return {all=>$all} if(@{$group{$l}} < 12);
  $level{$l}=fit_drive_matrix($group{$l}) or return {all=>$all};
 }
 return {all=>$all,level=>\%level};
}
sub row_response {
 my ($fit,$row)=@_;
 return ($fit->{level} && defined($row->{level}) && $fit->{level}{$row->{level}}) || $fit->{all};
}

# Change in drive that brings one colour to its target. When a channel would
# have to go above fully on, the colour is too bright for the panel: it aims for
# the same colour as bright as it can be. Going for the lowest error instead adds
# another channel to make up brightness, which turns a bright orange yellow, and
# the colours around it that the panel can show would follow. When a channel
# would have to go below off, the change that ends closest is used.
# With $limit_later the first of these is left to the LUT, which stops at fully
# on by itself (see apply_hdr_correction). Colours a little less bright take
# part of this change, and a change cut short here would leave them short too.
# A colour that is already fully on keeps the rule above.
sub _needed_change {
 my ($p,$inv,$row,$white,$limit_later)=@_;
 my $now=$row->{drive};
 my $target=$row->{target};
 my $need=matrix3_vector_multiply($inv,[ map { $target->[$_]-$row->{measured}[$_] } (0..2) ]);
 # Drive is a straight line in the brightness of the target, so the brightest
 # one that fits follows directly.
 my $share=1;
 my $per=matrix3_vector_multiply($inv,$target);
 foreach my $c (0..2) {
  my $full=$now->[$c]+$need->[$c];
  next if($full <= 1.002 || $per->[$c] <= 0);
  my $fits=1-($full-1)/$per->[$c];
  $share=$fits if($fits < $share);
 }
 my ($top)=sort { $b <=> $a } @{$now};
 my $most=($limit_later && $top < 0.95) ? 4 : 1;
 if($share < 1 && $most == 1) {
  $share=0.5 if($share < 0.5);
  $target=[ map { $_*$share } @{$target} ];
  $need=matrix3_vector_multiply($inv,[ map { $target->[$_]-$row->{measured}[$_] } (0..2) ]);
 }
 return $need if(!$white || !grep { $now->[$_]+$need->[$_] < -0.002 || $now->[$_]+$need->[$_] > $most+0.002 } (0..2));
 my $error=sub {
  my ($drive)=@_;
  my $xyz=matrix3_vector_multiply($p,[ map { $drive->[$_]-$now->[$_] } (0..2) ]);
  my $de=delta_e_2000_xyz([ map { my $v=$row->{measured}[$_]+$xyz->[$_]; $v > 1e-6 ? $v : 1e-6 } (0..2) ],$target,$white);
  return defined($de) ? $de : 1e9;
 };
 my @best=map { _clamp($_,0,$most) } @{$now};
 my $lowest=$error->(\@best);
 my @start=map { _clamp($now->[$_]+$need->[$_],0,$most) } (0..2);
 my $e=$error->(\@start);
 if($e < $lowest) { @best=@start; $lowest=$e; }
 for(my $step=0.1;$step > 0.0004;$step/=2) {
  my $moved=1;
  my $turns=0;
  while($moved && $turns++ < 40) {
   $moved=0;
   for my $c (0..2) { for my $sign (1,-1) {
    my @try=@best;
    $try[$c]=_clamp($try[$c]+$sign*$step,0,$most);
    next if($try[$c] == $best[$c]);
    my $new=$error->(\@try);
    if($new < $lowest-1e-6) { @best=@try; $lowest=$new; $moved=1; }
   }}
  }
 }
 return [ map { $best[$_]-$now->[$_] } (0..2) ];
}

# rows: {signal=>[0..1], drive=>[linear], measured=>XYZ, target=>XYZ}
# $level_weight says how much a difference in brightness counts as distance.
# It is higher when every hue was measured at several levels, because then a dim
# colour has dim neighbours of its own to follow.
sub sdr_correction {
 my ($rows,$gain,$white,$level_weight)=@_;
 my $fit=fit_response($rows) or return undef;
 my @points;
 foreach my $row (@{$rows}) {
  my $y=$row->{target}[1];
  my $peak=0;
  foreach my $v (@{$row->{signal}}) { $peak=$v if($v > $peak); }
  next if(!$y || $y <= 0 || $peak <= 0);
  my $p=row_response($fit,$row);
  my $inv=matrix3_inverse($p) or return undef;
  my $need=_needed_change($p,$inv,$row,$white);
  push @points,{ chroma=>[ map { $_/$peak } @{$row->{signal}} ], level=>$peak,
   per_y=>[ map { $gain*($row->{weight}//1)*$_/$y } @{$need} ] };
 }
 return undef if(@points < 6);
 return {points=>\@points,level_weight=>$level_weight||0.3};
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
  my $q=$corr->{level_weight}*($p->{level}-$peak)**2;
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
  next if($hi == $lo || ($neutral_span && $lo == 0 && $hi == 1));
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
 balance_grey_neighbours(\@out,$n,$order) if($neutral_span);
 return \@out;
}

# Where a colour sits between the measured ones. $light is linear light in the
# container primaries, $to_target converts it to the target primaries (P3).
# Hues are numbered red, yellow, green, cyan, blue, magenta. Returns the
# neighbouring primary and secondary, the position between them (0 to 1) and
# the saturation (0 for grey, 1 on the edge of the target gamut).
sub hdr_colour_position {
 my ($light,$to_target)=@_;
 my @p=map { $_ > 0 ? $_ : 0 } @{matrix3_vector_multiply($to_target,$light)};
 my ($hi,$lo)=(0,0);
 for my $c (1,2) { $hi=$c if($p[$c] > $p[$hi]); $lo=$c if($p[$c] <= $p[$lo]); }
 return (0,1,0,0) if($p[$hi] <= 0 || $hi == $lo);
 my $mid=$p[3-$hi-$lo];
 my $range=$p[$hi]-$p[$lo];
 return ($hi*2,(3,5,1)[$lo],($range > 0 ? ($mid-$p[$lo])/$range : 0),$range/$p[$hi]);
}

# The change a colour needs grows slowly while it is pale and quickly near full
# saturation. On this scale it is close to a straight line, so the pale
# colours between grey and the palest measured patch are not over-corrected.
sub _hdr_saturation_scale { my ($sat)=@_; return $sat <= 0 ? 0 : $sat >= 1 ? 1 : $sat**3; }

# Slopes for a curve through the points that never overshoots them.
sub _curve_slopes {
 my ($x,$y)=@_;
 my $n=scalar(@{$x});
 my (@h,@d,@m);
 for my $i (0..$n-2) { $h[$i]=$x->[$i+1]-$x->[$i]; $d[$i]=($y->[$i+1]-$y->[$i])/$h[$i]; }
 $m[0]=$d[0]; $m[$n-1]=$d[$n-2];
 for my $i (1..$n-2) {
  my ($a,$b)=(2*$h[$i]+$h[$i-1],$h[$i]+2*$h[$i-1]);
  $m[$i]=($d[$i-1]*$d[$i] > 0) ? ($a+$b)/($a/$d[$i-1]+$b/$d[$i]) : 0;
 }
 return \@m;
}

# How much of the change a colour gets for its error. A small error is mostly
# reading noise, and correcting it would only move a colour that is right.
sub _hdr_error_weight {
 my ($row,$white)=@_;
 return 1 if(!$white);
 my $de=delta_e_2000_xyz($row->{measured},$row->{target},$white);
 return 1 if(!defined($de));
 return $de <= 0.5 ? 0 : 1-(0.5/$de)**2;
}

# Number of the in-between hue for a primary and its neighbouring secondary:
# 0 is between red and yellow, 5 between magenta and red.
sub _between_hue { my ($primary,$secondary)=@_; return (($secondary-$primary) % 6 == 1) ? $primary : $secondary; }

# rows: {level=>0.., peak=>brightest container channel in cd/m2, light=>[3],
#        drive=>[linear], measured=>XYZ, target=>XYZ}
# The main hues are measured at every level. An in-between hue is measured at
# one level or more; how far it is from the average of its two neighbours there
# is interpolated between those levels and held beyond them. A row marked
# "accent" is a single colour between those
# (golden yellow), whose own difference from all of that is added around it.
sub hdr_correction {
 my ($rows,$to_target,$gain,$white)=@_;
 my $fit=fit_response($rows) or return undef;
 my (@levels,@between,@accent);
 foreach my $row (@{$rows}) {
  my $y=$row->{target}[1];
  next if(!$y || $y <= 0);
  my ($primary,$secondary,$between,$sat)=hdr_colour_position($row->{light},$to_target);
  my $p=row_response($fit,$row);
  my $inv=matrix3_inverse($p) or return undef;
  my $need=_needed_change($p,$inv,$row,$white,1);
  my $level=$levels[$row->{level}]||={log=>log($row->{peak}),hues=>[ map { [] } (0..5) ]};
  my $weight=$gain*($row->{weight}//1)*_hdr_error_weight($row,$white);
  my $point=[_hdr_saturation_scale($sat),map { $weight*$_/$y } @{$need}];
  my $signal=$between > 0 ? $between**(1/2.2) : 0;
  if($row->{accent}) { push @accent,{primary=>$primary,secondary=>$secondary,at=>$signal,log=>log($row->{peak}),point=>$point}; next; }
  if($signal > 0.25 && $signal < 0.75) { push @{$between[_between_hue($primary,$secondary)]},{level=>$level,point=>$point}; next; }
  push @{$level->{hues}[$between < 0.5 ? $primary : $secondary]},$point;
 }
 @levels=sort { $a->{log} <=> $b->{log} } grep { $_ } @levels;
 return undef if(!@levels);
 foreach my $level (@levels) {
  foreach my $hue (@{$level->{hues}}) { $hue=_saturation_curve($hue) or return undef; }
 }
 foreach my $h (0..5) {
  next if(!$between[$h]);
  my %at;
  foreach my $b (@{$between[$h]}) {
   my ($sat,@change)=@{$b->{point}};
   my @p=_hue_change($b->{level}{hues}[$h],$sat);
   my @s=_hue_change($b->{level}{hues}[($h+1) % 6],$sat);
   push @{$at{$b->{level}{log}}},[$sat,map { $change[$_]-($p[$_]+$s[$_])/2 } (0..2)];
  }
  my @own;
  foreach my $log (sort { $a <=> $b } keys %at) {
   my $curve=_saturation_curve($at{$log}) or return undef;
   push @own,{log=>$log,curve=>$curve};
  }
  $between[$h]=\@own;
 }
 my $corr={levels=>\@levels,to_target=>$to_target,between=>\@between};
 my @own;
 foreach my $a (sort { $a->{log} <=> $b->{log} } @accent) {
  my ($sat,@change)=@{$a->{point}};
  my @rest=_colour_change($corr,$a->{primary},$a->{secondary},$a->{at},$sat,$a->{log});
  push @own,{%{$a},sat=>$sat,change=>[ map { $change[$_]-$rest[$_] } (0..2) ]};
 }
 $corr->{accent}=\@own if(@own);
 return $corr;
}

# Curve from grey through [scaled saturation, change r, g, b] points.
sub _saturation_curve {
 my ($points)=@_;
 return undef if(!@{$points});
 my @at=([0,0,0,0],sort { $a->[0] <=> $b->[0] } @{$points});
 for my $i (1..$#at) { return undef if($at[$i][0]-$at[$i-1][0] < 0.001); }
 my @x=map { $_->[0] } @at;
 my @curves;
 for my $c (1..3) { my @y=map { $_->[$c] } @at; push @curves,{y=>\@y,m=>_curve_slopes(\@x,\@y)}; }
 return {x=>\@x,curves=>\@curves};
}

# Keep greys where they are on a TV that mixes the points next to grey into
# them. Around the grey at step k lie three points with one channel a step up
# and three with two. For each three, the average difference from an
# untouched LUT is taken out, which leaves every mix of them on the grey line.
sub balance_grey_neighbours {
 my ($u16,$n,$order)=@_;
 my $d=$n-1;
 my $at=sub { my ($r,$g,$b)=@_; return $order eq "r_fastest" ? 3*($r+$n*($g+$n*$b)) : 3*($b+$n*($g+$n*$r)); };
 for my $k (1..$d-1) { foreach my $set ([[1,0,0],[0,1,0],[0,0,1]],[[0,1,1],[1,0,1],[1,1,0]]) {
  my @node=map { [ $at->(map { $k+$_ } @{$_}),$_ ] } @{$set};
  for my $c (0..2) {
   my $mean=0;
   $mean+=($u16->[$_->[0]+$c]-($k+$_->[1][$c])/$d*4095)/3 foreach(@node);
   $u16->[$_->[0]+$c]=int(_clamp($u16->[$_->[0]+$c]-$mean,0,4095)+0.5) foreach(@node);
  }
 }}
 return $u16;
}

# The one or two entries, sorted by level, around a level and their shares.
sub _level_parts {
 my ($list,$log)=@_;
 my $k=0; $k++ while($k < $#{$list} && $log > $list->[$k+1]{log});
 return [$list->[$k],1] if($k == $#{$list});
 my $f=_clamp(($log-$list->[$k]{log})/($list->[$k+1]{log}-$list->[$k]{log}),0,1);
 return ([$list->[$k],1-$f],[$list->[$k+1],$f]);
}

# Change per unit of target luminance for a colour: its place between two
# neighbouring hues in signal steps, its scaled saturation and its level.
sub _colour_change {
 my ($corr,$primary,$secondary,$between,$sat,$log)=@_;
 my $levels=$corr->{levels};
 my $i=0; $i++ while($i < $#{$levels} && $log > $levels->[$i+1]{log});
 my $next=$i < $#{$levels} ? $i+1 : $i;
 my $t=$next > $i ? _clamp(($log-$levels->[$i]{log})/($levels->[$next]{log}-$levels->[$i]{log}),0,1) : 0;
 my @change=(0,0,0);
 foreach my $part ([$i,1-$t],[$next,$t]) {
  next if($part->[1] <= 0);
  my $hues=$levels->[$part->[0]]{hues};
  my @p=_hue_change($hues->[$primary],$sat);
  my @s=_hue_change($hues->[$secondary],$sat);
  $change[$_]+=$part->[1]*((1-$between)*$p[$_]+$between*$s[$_]) for(0..2);
 }
 my $own=$corr->{between} ? $corr->{between}[_between_hue($primary,$secondary)] : undef;
 if($own) {
  # Full effect at the in-between hue, none at the main hues beside it.
  my $w=$between < 0.5 ? 2*$between : 2*(1-$between);
  foreach my $part (_level_parts($own,$log)) {
   my ($entry,$share)=@{$part};
   my @more=_hue_change($entry->{curve},$sat);
   $change[$_]+=$w*$share*$more[$_] for(0..2);
  }
 }
 my @near=grep { $_->{primary} == $primary && $_->{secondary} == $secondary } @{$corr->{accent}||[]};
 if(@near && $between > 0.5 && $between < 1) {
  # Fades out toward the measured hues on either side and toward the pale
  # colours, which have patches of their own.
  my $a=$near[0];
  my $w=$between < $a->{at} ? ($between-0.5)/($a->{at}-0.5) : (1-$between)/(1-$a->{at});
  $w*=_clamp(($sat/$a->{sat}-0.35)/0.65,0,1);
  foreach my $part (_level_parts(\@near,$log)) {
   $change[$_]+=$w*$part->[1]*$part->[0]{change}[$_] for(0..2);
  }
 }
 return @change;
}

sub _hue_change {
 my ($hue,$sat)=@_;
 my $x=$hue->{x};
 $sat=$x->[-1] if($sat > $x->[-1]);
 my $i=0; $i++ while($i < $#{$x}-1 && $sat > $x->[$i+1]);
 my $h=$x->[$i+1]-$x->[$i];
 my $t=($sat-$x->[$i])/$h;
 my ($t2,$t3)=($t*$t,$t*$t*$t);
 my @w=(2*$t3-3*$t2+1,($t3-2*$t2+$t)*$h,3*$t2-2*$t3,($t3-$t2)*$h);
 return map { $w[0]*$_->{y}[$i]+$w[1]*$_->{m}[$i]+$w[2]*$_->{y}[$i+1]+$w[3]*$_->{m}[$i+1] } @{$hue->{curves}};
}

# Returns new 12-bit values for a cube of $n points per side. The LUT sits
# behind the TV's tone curve: its input 1.0 is the white the TV reaches
# ($white_y) and its values follow a power curve of $gexp.
# $y_row gives the target luminance of a container light triplet.
sub apply_hdr_correction {
 my ($u16,$n,$order,$corr,$gexp,$white_y,$y_row,$neutral_span)=@_;
 my @out=@{$u16};
 my $d=$n-1;
 my @light=map { ($_/$d)**$gexp*$white_y } (0..$d);
 $neutral_span||=0;
 for my $a (0..$d) { for my $g (0..$d) { for my $c (0..$d) {
  my ($r,$b)=($order eq "r_fastest") ? ($c,$a) : ($a,$c);
  my ($hi,$lo)=($r,$r);
  foreach my $v ($g,$b) { $hi=$v if($v > $hi); $lo=$v if($v < $lo); }
  next if($hi == $lo || ($neutral_span && $lo == 0 && $hi == 1));
  my $at=3*($c+$n*($g+$n*$a));
  my @l=($light[$r],$light[$g],$light[$b]);
  my ($primary,$secondary,$between,$sat)=hdr_colour_position(\@l,$corr->{to_target});
  next if($sat <= 0);
  $sat=_hdr_saturation_scale($sat);
  # Even steps between hues are even steps in signal, not in light.
  $between=$between**(1/$gexp);
  my @change=_colour_change($corr,$primary,$secondary,$between,$sat,log($light[$hi]));
  my $y=$y_row->[0]*$l[0]+$y_row->[1]*$l[1]+$y_row->[2]*$l[2];
  my @lin=map { ($u16->[$at+$_]/4095)**$gexp } (0..2);
  # A colour the panel cannot reach keeps its hue: all three channels stop
  # together when the first one is fully on.
  my $room=1;
  foreach my $k (0..2) {
   $change[$k]*=$y;
   next if($change[$k] <= 1e-9);
   my $r2=(1-$lin[$k])/$change[$k];
   $room=$r2 if($r2 < $room);
  }
  $room=0 if($room < 0);
  $out[$at+$_]=int(_clamp($lin[$_]+$room*$change[$_],0,1)**(1/$gexp)*4095+0.5) for(0..2);
 }}}
 balance_grey_neighbours(\@out,$n,$order) if($neutral_span);
 return \@out;
}

1;
