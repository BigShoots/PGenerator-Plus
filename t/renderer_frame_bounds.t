use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;

# The pattern file fills fixed per-frame tables (frame times, names, and the
# per-draw colour/shape/position tables). A pattern with more frames, or more
# draws in one frame, than the tables hold used to write past their end. The
# real update(), draw() and set_values() are compiled against small
# bounds-checked tables and driven past both limits.
sub read_file {
    open my $fh, '<', $_[0] or die "$_[0]: $!";
    local $/;
    return <$fh>;
}

my $tmp = tempdir(CLEANUP => 1);
mkdir "$tmp/running" or die "$!";
my @compiler = split(" ", $ENV{CXX} || "");
@compiler = ("c++") if(!@compiler);

sub compile {
    my ($source, $binary) = @_;
    my $log = "$tmp/compile.log";
    my $command = join(" ", map {"'$_'"} (@compiler, '-std=c++11', '-O0', $source, '-o', $binary));
    my $status = system("$command >'$log' 2>&1");
    return ($status == 0 ? "" : "$compiler[0] exited with status $status", -f $log ? read_file($log) : "");
}
open my $probe, '>', "$tmp/probe.cpp" or die "$!";
print {$probe} "int main(){return 0;}\n";
close $probe;
my ($no_compiler) = compile("$tmp/probe.cpp", "$tmp/probe");
plan skip_all => "No working C++ compiler (@compiler): $no_compiler" if($no_compiler);

# Every table in the header is sized by the two limits update() enforces.
my $header = read_file("$Bin/../src/pattern_generator/src/ofApp.h");
like($header, qr/static const int MAX_FRAMES=\d+;/, 'frame limit declared');
like($header, qr/static const int MAX_DRAWS_PER_FRAME=\d+;/, 'per-frame draw limit declared');
my @tables = $header =~ /^\s*[\w:]+(?:\s+[\w:]+)*\s+((?:arr_\w+|n_draw)\[[^;]*);/mg;
cmp_ok(scalar(@tables), '>=', 22, 'frame tables located') or diag("@tables");
my @odd = grep { !/^\w+\[MAX_FRAMES\](?:\[MAX_DRAWS_PER_FRAME\])?$/ } @tables;
ok(!@odd, 'every frame table is sized by MAX_FRAMES / MAX_DRAWS_PER_FRAME') or diag("@odd");

my $source = read_file("$Bin/../src/pattern_generator/src/ofApp.cpp");
my (@methods, @missing);
for my $name (qw(update draw set_values)) {
    my ($method) = $source =~ /(^void ofApp::\Q$name\E\s*\([^)]*\)\s*\{.*?^\})/ms;
    defined($method) ? push(@methods, $method) : push(@missing, $name);
}
ok(!@missing, 'locate update/draw/set_values') or diag("not extracted: @missing");
my ($checked_const) = $source =~ /^(static const size_t MAX_PATTERN_FIELD_LEN[^\n]*\n)/m;
my ($checked_fn) = $source =~ /(^static std::string checked_field\(.*?^\}\n)/ms;
my ($parse_fns) = $source =~ m{(^// Numeric pattern-file fields\..*?^static bool pattern_int_fields\(.*?^\}\n)}ms;
ok(defined($checked_const) && defined($checked_fn) && defined($parse_fns), 'locate pattern-field helpers');

SKIP: {
    skip('renderer code could not be extracted', 2) if(@missing || !defined($parse_fns));
    my $harness = read_file("$Bin/fixtures/renderer_frame_bounds.cpp");
    $harness =~ s{// CHECKED_FIELD_HELPER}{"$checked_const\n$checked_fn\n$parse_fns"}e;
    $harness =~ s{// REAL_RENDERER_METHODS}{join("\n", @methods)}e;
    open my $cpp, '>', "$tmp/frames.cpp" or die "$!";
    print {$cpp} $harness;
    close $cpp;
    my ($failed, $output) = compile("$tmp/frames.cpp", "$tmp/frames");
    ok(!$failed, 'compile real renderer methods against bounds-checked tables') or diag($output);
    skip('harness did not compile', 1) if($failed);
    is(system("$tmp/frames", $tmp), 0, 'excess frames and draws are dropped without overrunning the tables');
}
done_testing();
