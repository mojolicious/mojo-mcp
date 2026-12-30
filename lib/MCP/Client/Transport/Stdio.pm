package MCP::Client::Transport::Stdio;
use Mojo::Base 'MCP::Client::Transport', -signatures;

use IPC::Open3 qw(open3);
use List::Util qw(first);
use MCP::Client::Exception;
use MCP::Constants qw(META_SUBSCRIPTION_ID);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Promise;
use POSIX       qw(WNOHANG);
use Time::HiRes qw(sleep time);

# Only sockets can be watched for new input on Windows
use constant CAN_WATCH => $^O ne 'MSWin32';

use if !CAN_WATCH, 'Win32API::File' => qw(GetOsFHandle HANDLE_FLAG_INHERIT SetHandleInformation);

# How long to wait for the server to exit, before and after asking for it with a signal
use constant GRACE_PERIOD => 2;

has 'command';

sub DESTROY ($self) {
  local ($., $@, $!, $^E, $?);
  $self->close;
}

sub cancel ($self, $id) {
  return unless my $request = delete $self->{pending}{$id};
  $request->{promise}->resolve(undef);
  $self->_write({jsonrpc => '2.0', method => 'notifications/cancelled', params => {requestId => $id}});
}

sub close ($self) {
  return $self unless my $process = delete $self->{process};

  # Promises and event loop might already be gone during global destruction
  my $is_exiting = ${^GLOBAL_PHASE} eq 'DESTRUCT';
  my ($stdin, $stdout) = @$process{qw(stdin stdout)};
  unless ($is_exiting) { Mojo::IOLoop->singleton->reactor->remove($_) for $stdin, $stdout }
  CORE::close $stdin if $stdin;

  for my $signal (qw(TERM KILL)) {
    last if _wait($process->{pid});
    kill $signal, $process->{pid};
  }
  _wait($process->{pid});
  CORE::close $stdout if $stdout;

  return $self if $is_exiting;
  my $pending = delete $self->{pending} // {};
  $_->{promise}->reject(MCP::Client::Exception->new('Connection closed')) for values %$pending;
  return $self;
}

sub send_p ($self, $message, $cb, $options = {}) {
  return Mojo::Promise->reject(MCP::Client::Exception->new("Can't start server: $@"))
    unless $self->_is_running || eval { $self->_start; 1 };

  my $promise = Mojo::Promise->new;
  my ($id, $method, $params) = @$message{qw(id method params)};
  if (defined $id) {
    my $token = ($params->{_meta} // {})->{progressToken};
    $self->{pending}{$id}
      = {cb => $cb, is_stream => $method eq 'subscriptions/listen', promise => $promise, token => $token};
  }
  else { $promise->resolve(undef) }

  $self->_write($message);
  unless (CAN_WATCH) { $self->_read while $self->{pending}{$id // ''} }
  return $promise;
}

sub _dispatch ($self, $message) {
  my $pending = $self->{pending};
  if (defined(my $id = $message->{id})) {
    return unless my $request = delete $pending->{$id};
    return $request->{promise}->resolve($message);
  }

  return unless my $request = $self->_find($message->{params} // {});
  $request->{cb}->($message);
}

# All requests share one channel, and log messages do not say which request they belong to
sub _find ($self, $params) {
  my $pending = $self->{pending};
  if (defined(my $id    = ($params->{_meta} // {})->{+META_SUBSCRIPTION_ID})) { return $pending->{$id} }
  if (defined(my $token = $params->{progressToken})) {
    return first { ($_->{token} // '') eq $token } values %$pending;
  }
  return first { !$_->{is_stream} } values %$pending;
}

sub _is_running ($self) {
  return 0 unless my $process = $self->{process};
  return 1 unless _wait($process->{pid}, 0);
  $self->close;
  return 0;
}

sub _read ($self) {
  my $process = $self->{process};
  my $size    = sysread $process->{stdout}, $process->{input}, 131072, length $process->{input};
  return if !defined $size && ($!{EAGAIN} || $!{EINTR});
  return $self->close unless $size;

  while ((my $pos = index $process->{input}, "\n") >= 0) {
    my $line    = substr $process->{input}, 0, $pos + 1, '';
    my $message = eval { decode_json($line) };
    $self->_dispatch($message) if ref $message eq 'HASH';
  }
  $self->_watch;
}

sub _start ($self) {
  local *CHILD;
  pipe CHILD, my $stdin or die "Can't create pipe: $!";

  # A server on Windows would inherit this end of the pipe too, and then never see the end of its own input
  unless (CAN_WATCH) {
    SetHandleInformation(GetOsFHandle($stdin), HANDLE_FLAG_INHERIT(), 0) or die "Can't change pipe: $^E";
  }

  my $pid = open3('<&CHILD', my $stdout, '>&STDERR', @{$self->command});
  binmode $_, ':raw' for $stdin, $stdout;
  $stdin->blocking(0) if CAN_WATCH;
  $self->{process} = {input => '', output => '', pid => $pid, stdin => $stdin, stdout => $stdout};
  $self->{pending} = {};
}

# Returns true once the process is gone, or right away in a fork, where it is not a child of the current process
sub _wait ($pid, $timeout = GRACE_PERIOD) {
  my $end = time + $timeout;
  until (waitpid $pid, WNOHANG) {
    return 0 if time >= $end;
    sleep 0.01;
  }
  return 1;
}

# The event loop should only be kept busy as long as there is something to wait for
sub _watch ($self) {
  return unless CAN_WATCH && (my $process = $self->{process});

  my $reactor = Mojo::IOLoop->singleton->reactor;
  my ($stdin, $stdout) = @$process{qw(stdin stdout)};
  if (keys %{$self->{pending}}) {
    $reactor->io($stdout => sub { $self->_read })->watch($stdout, 1, 0);
  }
  else { $reactor->remove($stdout) }
  if (length $process->{output}) {
    $reactor->io($stdin => sub { $self->_write })->watch($stdin, 0, 1);
  }
  else { $reactor->remove($stdin) }
}

sub _write ($self, $message = undef) {
  return unless my $process = $self->{process};
  $process->{output} .= encode_json($message) . "\n" if $message;

  while (length $process->{output}) {
    if (defined(my $size = syswrite $process->{stdin}, $process->{output})) {
      substr $process->{output}, 0, $size, '';
      next;
    }
    next if $!{EINTR};
    return $!{EAGAIN} ? $self->_watch : $self->close;
  }
  $self->_watch;
}

1;

=encoding utf8

=head1 NAME

MCP::Client::Transport::Stdio - Stdio transport for clients

=head1 SYNOPSIS

  use MCP::Client;

  my $client = MCP::Client->new(command => ['perl', 'server.pl']);
  my $tools  = $client->list_tools;

=head1 DESCRIPTION

L<MCP::Client::Transport::Stdio> starts a server as a subprocess for L<MCP::Client>, and talks to it with its standard
input and output. Everything the server writes to standard error is passed through.

The server is started when the first request is made, and stopped when the object is destroyed. If it exits in between,
all pending requests are rejected, and the next one starts it again.

On Windows requests block until there is a response, even with the non-blocking API, and cannot be interrupted by a
timeout.

=head1 ATTRIBUTES

L<MCP::Client::Transport::Stdio> implements the following attributes.

=head2 command

  my $command = $stdio->command;
  $stdio      = $stdio->command(['perl', 'server.pl']);

The command to start the server with and its arguments, as an array reference.

=head1 METHODS

L<MCP::Client::Transport::Stdio> inherits all methods from L<MCP::Client::Transport> and implements the following new
ones.

=head2 cancel

  $stdio->cancel($id);

Send a C<notifications/cancelled> notification for a request, see L<MCP::Client::Transport/"cancel">.

=head2 close

  $stdio = $stdio->close;

Stop the server and reject all pending requests. The server is asked to exit by closing its standard input, and killed
if it does not do so within a few seconds.

=head2 send_p

  my $promise = $stdio->send_p($message, sub ($notification) {...});

Send a JSON-RPC message to the server, see L<MCP::Client::Transport/"send_p">. Log messages do not say which request
they belong to, so with more than one at a time any of them might receive it.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
