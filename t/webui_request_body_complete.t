#!/usr/bin/perl
# The WebUI used to dispatch a request whose body stopped short of its
# Content-Length (client hung up, timed out, or the link dropped mid-upload):
# the key=value and JSON handlers then applied whatever fields had arrived.
# It also had no ceiling on Content-Length. webui_read_request_body() now
# answers 400 for an incomplete body and 413 for an oversized one before any
# handler runs.
use strict;
use warnings;
no warnings qw(redefine once);
use FindBin qw($Bin);
use Socket;
use IO::Handle;
use IO::Select;
use Test::More;
require "$Bin/../usr/share/PGenerator/webui.pm";
BAIL_OUT("webui.pm has no webui_read_request_body") unless defined &main::webui_read_request_body;

$main::WEBUI_BODY_READ_TIMEOUT = 2;

# Feed $wire (minus the headers already consumed) through a real socket.
sub read_body {
  my ($req, $prefix, $rest, $close) = @_;
  socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die "socketpair: $!";
  $a->autoflush(1);
  print $a $rest if length $rest;
  shutdown($a, 1) if $close;
  $b->blocking(0);
  my @r = main::webui_read_request_body($b, IO::Select->new($b), $req, $prefix);
  close $a; close $b;
  return @r;
}

my $hdr = sub { "POST /api/config HTTP/1.1\r\nHost: x\r\n" . join('', map { "$_\r\n" } @_) . "\r\n" };

my ($body, $rej) = read_body($hdr->("Content-Length: 11"), "a=1", "&b=2&c=3", 1);
is($rej, "", 'complete body is accepted');
is($body, "a=1&b=2&c=3", 'header overshoot and the rest are joined');

($body, $rej) = read_body($hdr->("Content-Length: 11"), "a=1", "&b=2", 1);
is($rej, "400 Bad Request", 'body cut short by the peer closing is rejected');

{
  my $t = time();
  ($body, $rej) = read_body($hdr->("Content-Length: 11"), "a=1", "&b", 0);
  is($rej, "400 Bad Request", 'body that stalls past the deadline is rejected');
  cmp_ok(time() - $t, '<=', 4, 'after the body deadline');
}

($body, $rej) = read_body($hdr->("Content-Length: " . ($main::WEBUI_MAX_BODY_BYTES + 1)), "", "", 1);
is($rej, "413 Payload Too Large", 'Content-Length above the cap is refused');
($body, $rej) = read_body($hdr->("Content-Length: 99999999999999999999999"), "", "", 1);
is($rej, "413 Payload Too Large", 'absurd Content-Length is refused');

($body, $rej) = read_body($hdr->(), "stray", "", 1);
is($rej, "", 'no Content-Length: nothing to read');
is($body, "", 'and the body is empty');

($body, $rej) = read_body($hdr->("X-Content-Length: 50"), "", "", 1);
is($rej, "", 'a header merely ending in Content-Length is not the body length');

($body, $rej) = read_body($hdr->("content-length: 3"), "", "a=1", 1);
is($body, "a=1", 'header name is case-insensitive');

# The handler acts on the verdict before dispatch.
my $src = do { local (@ARGV, $/) = "$Bin/../usr/share/PGenerator/webui.pm"; <> };
my ($h) = $src =~ /(sub webui_handle_request \(\@\) \{.*?\n\}\n)/s;
ok($h, 'found webui_handle_request');
$h //= '';
my $call = index($h, '&webui_read_request_body(');
ok($call > 0, 'handler reads the body through the checked reader');
ok($call < index($h, 'my ($method,$path)='), 'before the request is routed');
like(substr($h, $call, 800), qr/if\(\$body_reject ne ""\).*?return;/s, 'and returns without dispatching on a reject');

done_testing();
