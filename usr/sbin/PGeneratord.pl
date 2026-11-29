#!/usr/bin/perl
#
# Copyright (c) 2017-2018 Biasiotto Riccardo
# 
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
# 
# See the File README and COPYING for more detail about License
#
# Program: PGenerator.pl
# Version: 1.0
#
#########################################
#           Allocator settings          #
#########################################
# glibc 2.21 (the Pi4 BiasiLinux image) can deadlock when one thread calls
# fork() while another thread is creating a new malloc arena: fork's atfork
# handler takes malloc's list lock and then every arena lock, while
# _int_new_arena takes the new arena's lock and then the list lock (upstream
# glibc bug 19182, fixed in 2.23). The WebUI worker threads fork for every
# backtick and system() call, so under concurrent polling the daemon can
# wedge with every worker parked on the main-arena mutex while the listening
# socket's backlog fills -- alive, but answering nothing, not even /api/ping.
# Confining malloc to the main arena means no arena is ever created, so the
# lock-order inversion cannot form. glibc reads this variable once at process
# start, before any Perl code runs, so it must already be in the environment:
# re-exec this interpreter exactly once with it set. Harmless on newer glibc.
# Caveat: the init script starts perl with a file capability, which puts the
# process in secure-execution mode, and glibc 2.21 ignores MALLOC_* variables
# there; this setting only takes effect on starts without the capability. The
# fork wedge actually observed in the field is a different one (perl's
# descriptor table vs fork) and is prevented below by perlio_fd_table_presize.
# Skipped under `perl -c` ($^C): a syntax check must never start the daemon.
BEGIN {
 if(!$^C && !defined($ENV{"MALLOC_ARENA_MAX"})) {
  $ENV{"MALLOC_ARENA_MAX"}="1";
  exec($^X,$0,@ARGV) or warn "PGeneratord: could not re-exec with MALLOC_ARENA_MAX=1: $!";
 }
}

#########################################
#                Modules                #
#########################################
use Cwd;
use Config;
use Time::HiRes qw(usleep);
use IO::Socket::INET;
use IO::Select;
use Getopt::Long;
use File::Copy;
use threads;
use threads::shared;
use URI::Escape;
use MIME::Base64;
use XML::Simple;
use List::Util qw(sum);

#########################################
#              Shared Dir               #
#########################################
BEGIN { use lib $shared_dir="/usr/share/PGenerator"; }
chdir($shared_dir);

#########################################
#                 My pm                 #
#########################################
do "version.pm"       || die "Error";
do "command.pm"       || die "Error";
do "variables.pm"     || die "Error";
do "conf.pm"          || die "Error";
do "info.pm"          || die "Error";
do "file.pm"          || die "Error";
do "log.pm"           || die "Error";
do "pattern.pm"       || die "Error";
do "daemon.pm"        || die "Error";
do "client.pm"        || die "Error";
do "resolve.pm"       || die "Error";
do "discovery.pm"     || die "Error";
do "lg.pm"            || die "Error";
do "webui.pm"         || die "Error";
do "bash.pm"          || die "Error";
do "serial.pm"        || die "Error";

#############################################
#        Perl descriptor table              #
#############################################
# Must run before the first thread is created (command.pm,
# perlio_fd_table_presize explains the fork deadlock it prevents).
$perlio_fd_table_reaches=&perlio_fd_table_presize();

#############################################
#                Get Conf                   #
#############################################
&get_conf();

#############################################
#        LG: no auto-reconnect on boot      #
#############################################
# On every daemon start (boot or restart) drop any saved LG TV connection to
# the "disconnected" state so the WebUI never auto-dials a stored TV on load.
# The saved pairing/client_key is kept, so reconnecting is a single explicit
# Connect click. Rationale: the daemon is single-threaded, and auto-connecting
# to a TV that is powered off, has a new DHCP address, or has been swapped for
# a different set blocks every request for up to the LG helper timeout (~60s)
# - the "WebUI keeps going offline" symptom. Reconnect is now user-initiated.
&lg_mark_disconnected();
&webui_automation_boot_recover();

#############################################
#                  Bash                     #
#############################################
&bash();

#############################################
#                Serial                     #
#############################################
&serial();

#############################################
#               Start Daemon                #
#############################################
fork_pattern_daemon();
