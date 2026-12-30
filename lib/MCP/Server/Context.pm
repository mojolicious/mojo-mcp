package MCP::Server::Context;
use Mojo::Base 'Mojo::EventEmitter', -signatures;

use MCP::Constants qw(INSUFFICIENT_SCOPE);
use MCP::Exception;
use MCP::Server::Transport;

use constant LEVELS =>
  {debug => 0, info => 1, notice => 2, warning => 3, error => 4, critical => 5, alert => 6, emergency => 7};

has [qw(client_capabilities client_info controller input_responses log_level principal progress_token)];
has [qw(protocol_version request_state scopes stream)];
has transport => sub { MCP::Server::Transport->new };

sub cancel ($self) {
  return $self if $self->{cancelled}++;
  return $self->emit('cancelled');
}

sub has_scope ($self, @needed) {
  return 1 unless defined(my $scopes = $self->scopes);
  my %granted = map { $_ => 1 } @$scopes;
  for my $scope (@needed) { return 0 unless $granted{$scope} }
  return 1;
}

sub input_response ($self, $name) {
  my $response = ($self->input_responses // {})->{$name};
  return undef unless ref $response eq 'HASH';

  # Only elicitation has an action, sampling can have a list as content too
  return undef if exists $response->{action} && ref($response->{content} // {}) ne 'HASH';
  return $response;
}

sub is_cancelled ($self) { $self->{cancelled} ? 1 : 0 }

sub missing_capabilities ($self, $requests) {
  my $declared = $self->client_capabilities // {};
  $declared = {map { $_ => $declared->{$_} } grep { ref $declared->{$_} eq 'HASH' } keys %$declared};

  my $missing = {};
  for my $request (values %$requests) {
    my $method = $request->{method} // '';
    my $params = $request->{params} // {};

    if ($method eq 'elicitation/create') {
      my $mode      = $params->{mode} // 'form';
      my $supported = $declared->{elicitation};

      # No modes at all is the same as only form mode
      next if $supported && ($supported->{$mode} || ($mode eq 'form' && !$supported->{url}));
      $missing->{elicitation}{$mode} = {};
    }
    elsif ($method eq 'roots/list') { $missing->{roots} = {} unless $declared->{roots} }
    elsif ($method eq 'sampling/createMessage') {
      my $supported = $declared->{sampling};
      $missing->{sampling} //= {} unless $supported;
      $missing->{sampling}{tools} = {} if ($params->{tools} || $params->{toolChoice}) && !($supported // {})->{tools};
    }
  }
  return $missing;
}

sub notify ($self, $method, $params = {}) {
  return undef if $self->is_cancelled || !(my $stream = $self->stream);
  $stream->({jsonrpc => '2.0', method => $method, params => $params});
  return 1;
}

sub notify_log ($self, $level, $data) {
  return undef unless defined(my $minimum = $self->log_level);
  return undef unless (LEVELS->{$level} // 0) >= (LEVELS->{$minimum} // 0);
  return $self->notify('notifications/message', {level => $level, data => $data});
}

sub notify_progress ($self, $progress, $total = undef, $message = undef) {
  return undef unless defined(my $token = $self->progress_token);
  my $params = {progressToken => $token, progress => $progress};
  $params->{total}   = $total   if defined $total;
  $params->{message} = $message if defined $message;
  return $self->notify('notifications/progress', $params);
}

sub require_scope ($self, @needed) {
  return $self if $self->has_scope(@needed);
  MCP::Exception->throw_error(INSUFFICIENT_SCOPE, 'Insufficient scope', scopes => \@needed, status => 403);
}

1;

=encoding utf8

=head1 NAME

MCP::Server::Context - Request context container

=head1 SYNOPSIS

  use MCP::Server::Context;

  my $context = MCP::Server::Context->new;
  $context->notify_progress(1, 2, 'halfway');

=head1 DESCRIPTION

L<MCP::Server::Context> is everything your code can know about the current request, and the way to send notifications
while it is still running. It is usually created by a transport and available as L<MCP::Primitive/"context">.

=head1 EVENTS

L<MCP::Server::Context> inherits all events from L<Mojo::EventEmitter> and emits the following new ones.

=head2 cancelled

  $context->on(cancelled => sub ($context) { ... });

Emitted once when the client abandons the current request, either by closing its response stream or by sending a
C<notifications/cancelled> notification. Long running operations should stop as soon as practical.

  my $id = Mojo::IOLoop->recurring(1 => sub { ... });
  $context->on(cancelled => sub ($context) { Mojo::IOLoop->remove($id) });

=head1 ATTRIBUTES

L<MCP::Server::Context> implements the following attributes.

=head2 client_capabilities

  my $capabilities = $context->client_capabilities;
  $context         = $context->client_capabilities({elicitation => {}});

Capabilities declared by the client for the current request, from
C<_meta.io.modelcontextprotocol/clientCapabilities>. Every request has to declare them, so this is only C<undef>
outside of request handling.

=head2 client_info

  my $info = $context->client_info;
  $context = $context->client_info({name => 'MyClient', version => '1.0.0'});

Name and version of the client making the current request, from C<_meta.io.modelcontextprotocol/clientInfo>, or
C<undef> if the client did not identify itself.

=head2 controller

  my $c    = $context->controller;
  $context = $context->controller(Mojolicious::Controller->new);

The L<Mojolicious::Controller> serving the current request, when the HTTP transport is in use.

=head2 input_responses

  my $responses = $context->input_responses;
  $context      = $context->input_responses({confirm => {action => 'accept', content => {ok => \1}}});

Responses to the input requests of an earlier C<input_required> result, keyed by the same names, or C<undef> if the
current request is not a retry. See L<MCP::Primitive/"input_required">.

=head2 log_level

  my $level = $context->log_level;
  $context  = $context->log_level('info');

The minimum severity of log messages the client wants for the current request, from
C<_meta.io.modelcontextprotocol/logLevel>, or C<undef> if the client asked for none.

=head2 principal

  my $principal = $context->principal;
  $context      = $context->principal('user@example.com');

The authenticated caller the current request belongs to, populated from the C<principal> key returned by the C<auth>
hook of the HTTP transport. Request state is bound to it, so state minted for one caller is never accepted from
another. C<undef> for unauthenticated requests.

=head2 progress_token

  my $token = $context->progress_token;
  $context  = $context->progress_token('tok-1');

The progress token provided by the client in C<_meta.progressToken>, or C<undef> if none was sent.

=head2 protocol_version

  my $version = $context->protocol_version;
  $context    = $context->protocol_version('2026-07-28');

The protocol version the current request was made with, from C<_meta.io.modelcontextprotocol/protocolVersion>.

=head2 request_state

  my $state = $context->request_state;
  $context  = $context->request_state({step => 2});

The data structure that was passed to L<MCP::Primitive/"input_required"> for an earlier C<input_required> result, or
C<undef> if there was none. State that was tampered with, has expired, belongs to a different L</"principal">, or was
made for another request, never gets this far. The server answers it with an C<INVALID_PARAMS> error.

Replay within L<MCP::Server/"state_timeout"> is not prevented; servers that need one-shot semantics have to enforce that
themselves, for example by embedding a nonce and remembering it.

=head2 scopes

  my $scopes = $context->scopes;
  $context   = $context->scopes(['mcp:read', 'mcp:write']);

OAuth scopes granted to the current request, as an array reference, populated from the C<auth> hook of the HTTP
transport. C<undef> (the default) imposes no scope restriction, so scopes are only enforced for authenticated
requests that provide them.

=head2 stream

  my $cb   = $context->stream;
  $context = $context->stream(sub ($notification) { ... });

Callback used by L</"notify"> to deliver notifications to the client. Set by the transport, you will only need it if you
are writing your own.

=head2 transport

  my $transport = $context->transport;
  $context      = $context->transport(MCP::Server::Transport::HTTP->new);

The transport handling the current request, defaults to an L<MCP::Server::Transport> object without any special
abilities.

=head1 METHODS

L<MCP::Server::Context> inherits all methods from L<Mojo::EventEmitter> and implements the following new ones.

=head2 cancel

  $context = $context->cancel;

Mark the current request as cancelled and emit the L</"cancelled"> event, at most once. Called by the transport when the
client goes away.

=head2 has_scope

  my $bool = $context->has_scope('mcp:write');
  my $bool = $context->has_scope('mcp:read', 'mcp:write');

Returns true if every given scope is present in L</"scopes">, or if L</"scopes"> is C<undef> (no restriction).

=head2 input_response

  my $response = $context->input_response('confirm');

A single response from L</"input_responses">, or C<undef> if there is none with this name, or it is malformed.
Everything inside of it comes from the client too, so check it like any other user input.

=head2 is_cancelled

  my $bool = $context->is_cancelled;

Returns true if the current request has been cancelled, for operations that cannot subscribe to the
L</"cancelled"> event and have to poll instead.

=head2 missing_capabilities

  my $missing = $context->missing_capabilities({confirm => {method => 'elicitation/create', params => {}}});

The capabilities a client would need to answer these input requests, but did not declare in L</"client_capabilities">, as
a hash reference that is empty if there are none. See also L<MCP::Primitive/"input_required">.

=head2 notify

  my $bool = $context->notify($method);
  my $bool = $context->notify($method, {foo => 'bar'});

Send a JSON-RPC notification on the response stream of the current request. Returns true on success, or C<undef> if
the request has been cancelled or is already done.

=head2 notify_log

  my $bool = $context->notify_log('info', 'Something happened');
  my $bool = $context->notify_log('error', {code => 23});

Send a C<notifications/message> JSON-RPC notification with the given severity and payload. Returns C<undef> unless
the client requested logging with C<_meta.io.modelcontextprotocol/logLevel> and the given severity is at or above
the level it asked for.

=head2 notify_progress

  my $bool = $context->notify_progress($progress);
  my $bool = $context->notify_progress($progress, $total);
  my $bool = $context->notify_progress($progress, $total, $message);

Send a C<notifications/progress> JSON-RPC notification for the progress token associated with the current request.
Returns true on success, or C<undef> if no progress token was provided by the client.

=head2 require_scope

  $context = $context->require_scope('mcp:write');
  $context = $context->require_scope('mcp:read', 'mcp:write');

Throw an L<MCP::Exception> unless L</"has_scope"> is true, so the client knows which scopes to request. Use it for
checks that depend on the arguments, L<MCP::Primitive/"scopes"> are checked automatically.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
