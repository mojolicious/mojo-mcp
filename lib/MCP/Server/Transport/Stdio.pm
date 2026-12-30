package MCP::Server::Transport::Stdio;
use Mojo::Base 'MCP::Server::Transport', -signatures;

use MCP::Server::Context;
use MCP::Server::Legacy qw(legacy_request);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Promise;
use Scalar::Util qw(blessed);

# Only sockets can be watched for new input on Windows
use constant CAN_WATCH => $^O ne 'MSWin32';

sub can_notify ($self) {1}

sub handle_notification ($self, $notification, $context) {
  return unless $notification->{method} eq 'notifications/cancelled';
  return unless defined(my $id = ($notification->{params} // {})->{requestId});
  if (my $subscription = delete $self->{subscriptions}{$id}) { $self->server->remove_subscription($subscription) }
  if (my $pending      = delete $self->{pending}{$id})       { $pending->{context}->cancel }
}

sub handle_requests ($self) {
  binmode STDIN,  ':raw';
  binmode STDOUT, ':raw';
  STDOUT->autoflush(1);

  my $buffer = '';
  while (defined(my $input = _read_line(\$buffer))) {
    next if $input eq '';
    my $request = eval { decode_json($input) };
    $self->_handle_request($request);
  }

  # No more requests, but there might still be results to deliver
  my @promises = map { $_->{promise} } values %{$self->{pending}};
  Mojo::Promise->all_settled(@promises)->wait if @promises;
}

sub prepare_request ($self, $request, $context) {

  # Legacy, the handshake decides the version for everything after it
  my $legacy = legacy_request($self->{handshake}, $request);
  $self->{handshake} = $legacy if $request->{method} eq 'initialize';
  $context->protocol_version($legacy);
}

sub _handle_promise ($self, $id, $context, $promise) {
  $promise = $promise->then(sub ($response) {
    return if $context->is_cancelled;
    delete $self->{pending}{$id};
    _print_response($response);
  });
  $self->{pending}{$id} = {context => $context, promise => $promise};
  $promise->wait unless CAN_WATCH;
}

sub _handle_request ($self, $request) {
  my $server  = $self->server;
  my $context = MCP::Server::Context->new(stream => \&_print_response, transport => $self);
  return unless my $response = $server->handle($request, $context);
  return _print_response($response) unless blessed $response;

  my $id = $request->{id};
  return $self->_handle_promise($id, $context, $response) if $response->isa('Mojo::Promise');
  $server->add_subscription($self->{subscriptions}{$id} = $response->stream(\&_print_response));
}

sub _print_response ($response) { print encode_json($response) . "\n" }

sub _read_line ($buffer) {
  my $eof;
  my $read = sub {
    my $size = sysread STDIN, $$buffer, 131072, length $$buffer;
    $eof = 1 if defined $size ? $size == 0 : !$!{EINTR};
  };

  # Requests are not handled from inside the event loop, so tools can still start it to wait for something
  my $reactor = Mojo::IOLoop->singleton->reactor;
  $reactor->io(\*STDIN, $read)->watch(\*STDIN, 1, 0) if CAN_WATCH;
  until ($eof || index($$buffer, "\n") >= 0) { CAN_WATCH ? $reactor->one_tick : $read->() }
  $reactor->remove(\*STDIN) if CAN_WATCH;
  return undef              if $$buffer eq '';

  my $pos  = index($$buffer, "\n");
  my $line = $pos < 0 ? substr($$buffer, 0, length($$buffer), '') : substr($$buffer, 0, $pos + 1, '');
  $line =~ s/\r?\n?$//;
  return $line;
}

1;

=encoding utf8

=head1 NAME

MCP::Server::Transport::Stdio - Stdio transport for MCP servers

=head1 SYNOPSIS

  use MCP::Server::Transport::Stdio;

  my $stdio = MCP::Server::Transport::Stdio->new;

=head1 DESCRIPTION

L<MCP::Server::Transport::Stdio> is a transport for MCP (Model Context Protocol) server that reads requests from
standard input (STDIN) and writes responses to standard output (STDOUT). It is designed for command-line tools and
debugging tasks.

All messages share the one channel, so a C<subscriptions/listen> request is answered with an acknowledgement
notification and then left open, with its JSON-RPC response withheld until the client cancels it.

While a primitive that returned a L<Mojo::Promise> is waiting for a result, other requests are handled, so responses can
be in a different order than the requests, and a C<notifications/cancelled> notification can cancel it. Everything else
blocks until it is done, and cannot be cancelled. On Windows, promises block too, because there is no way to wait for
them and for input at the same time.

=head1 METHODS

L<MCP::Server::Transport::Stdio> inherits all methods from L<MCP::Server::Transport> and implements the following new
ones.

=head2 can_notify

  my $bool = $stdio->can_notify;

Always returns true.

=head2 handle_notification

  $stdio->handle_notification($notification, $context);

Cancels requests and subscriptions for C<notifications/cancelled>.

=head2 handle_requests

  $stdio->handle_requests;

Reads requests from standard input and prints responses to standard output.

=head2 prepare_request

  $stdio->prepare_request($request, $context);

Recognizes clients using a previous protocol version, see L<MCP::Server::Legacy>.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
