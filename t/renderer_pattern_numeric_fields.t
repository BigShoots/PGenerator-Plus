use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);

# A malformed numeric pattern line (BG=broken,0,0, BITS=x, a short RGB list)
# used to throw out of update() and end the renderer. The real field parsers
# are compiled here and fed good and bad values; update() must not go back to
# throwing conversions or unchecked list indexing.

sub read_file {
 open my $fh, '<', $_[0] or die "$_[0]: $!";
 local $/;
 return <$fh>;
}
my $source=read_file("$Bin/../src/pattern_generator/src/ofApp.cpp");
my ($update)=$source=~/(^void ofApp::update\(\)\s*\{.*?^\})/ms;
ok(defined $update,'update() located');
unlike($update,qr/lexical_cast|stoi|atoi/,'update() has no throwing or unchecked conversions');
unlike($update,qr/\b(?:dimensions|rgbb?|positions)\[\d\]/,'update() does not index split lists unchecked');
like($update,qr/el\.size\(\)\s*<\s*2/,'a key without "=" cannot index past the split');
like($update,qr/"BG"[^\n]*\n\s*int v\[3\];\n\s*if\(pattern_int_fields\(/,'BG goes through the checked parser');
like($update,qr/"BITS"\s*&&\s*pattern_int_field\(/,'BITS only applies a parsed value');

my ($helpers)=$source=~m{(^// Numeric pattern-file fields\..*?^static bool pattern_int_fields\(.*?^\}\n)}ms;
ok(defined $helpers,'numeric field parsers located') or do { done_testing(); exit; };

my $tmp=tempdir(CLEANUP=>1);
my @compiler=split /\s+/,($ENV{CXX}||'c++');
open my $cpp,'>',"$tmp/fields.cpp" or die $!;
print $cpp <<"CPP";
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <sstream>
#include <string>
#include <vector>
static int warnings=0;
struct Sink { template<typename T> Sink &operator<<(const T &) { return *this; } };
static Sink ofLogWarning(const char *) { ++warnings; return Sink(); }
$helpers
static int bad(const char *m) { std::fprintf(stderr,"%s\\n",m); return 1; }
int main() {
 int x=7;
 if(!pattern_int_field("BITS","10",x) || x!=10) return bad("plain int");
 if(!pattern_int_field("BITS"," -3\\r",x) || x!=-3) return bad("sign and blanks");
 x=7;
 const char *junk[]={"","x","10x","1.5","99999999999999999999","--1",",",NULL};
 for(int k=0; junk[k]; k++) {
  if(pattern_int_field("BITS",junk[k],x)) return bad(junk[k]);
  if(x!=7) return bad("failed parse changed the value");
 }
 int v[3]={1,2,3};
 if(!pattern_int_fields("BG","16,32,48",3,v) || v[0]!=16 || v[1]!=32 || v[2]!=48) return bad("BG list");
 v[0]=1; v[1]=2; v[2]=3;
 const char *lists[]={"broken,0,0","1,2","1,2,3,4","1,,3","","1,2,",NULL};
 for(int k=0; lists[k]; k++) {
  if(pattern_int_fields("BG",lists[k],3,v)) return bad(lists[k]);
  if(v[0]!=1 || v[1]!=2 || v[2]!=3) return bad("failed list changed the values");
 }
 int d[2];
 if(!pattern_int_fields("DIM","100,50",2,d) || d[0]!=100 || d[1]!=50) return bad("DIM list");
 if(warnings!=13) return bad("each rejected line is logged once");
 std::puts("numeric pattern fields reject malformed values");
 return 0;
}
CPP
close $cpp;
my $pid=fork();
die "fork: $!" unless defined $pid;
if(!$pid) {
 open STDOUT,'>',"$tmp/cc.log" or die $!;
 open STDERR,'>&',\*STDOUT or die $!;
 exec @compiler,'-std=c++11','-O0',"$tmp/fields.cpp",'-o',"$tmp/fields";
 exit 127;
}
waitpid($pid,0);
SKIP: {
 skip 'no working C++ compiler',1 if($?!=0 && !-s "$tmp/cc.log");
 ok($?==0,'parsers compile') or diag(read_file("$tmp/cc.log"));
 is(system("$tmp/fields"),0,'malformed numeric values are rejected without touching the old value');
}
done_testing();
