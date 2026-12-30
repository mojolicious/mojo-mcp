package MCP::Server::Transport::HTTP;
use Mojo::Base 'MCP::Server::Transport', -signatures;

use List::Util     qw(first);
use MCP::Constants qw(HEADER_MISMATCH META_PROTOCOL_VERSION);
use MCP::Headers   qw(decode_header name_header param_headers param_matches);
use MCP::Exception;
use MCP::Server::Context;
use MCP::Server::Legacy qw(is_legacy legacy_request);
use Mojo::IOLoop;
use Mojo::JSON   qw(to_json);
use Mojo::Util   qw(dumper);
use Scalar::Util qw(blessed);

use constant DEBUG => $ENV{MCP_DEBUG} || 0;

use constant LOCAL_ORIGIN => qr!^https?://(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?\z!;

has 'auth';
has challenge_scopes => sub { [] };
has heartbeat        => 30;
has 'metadata_url';
has 'origins';
has streaming => 0;

sub can_notify ($self) { $self->streaming ? 1 : 0 }

sub handle_error ($self, $err, $context) {
  my $c = $context->controller;
  $c->stash('mcp.status' => $err->status) if defined $err->status;
  return unless my $scopes = $err->scopes;
  my $challenge = $self->_challenge_header(error => 'insufficient_scope', scope => join(' ', @$scopes));
  $c->res->headers->header('WWW-Authenticate' => $challenge);
}

sub handle_request ($self, $c) {
  return $c->render(json => {error => 'Origin not allowed'}, status => 403) unless $self->_check_origin($c);

  if (my $auth = $self->auth) {
    return $self->_unauthorized($c) unless my $info = $auth->($c);
    $c->stash('mcp.auth' => $info);
  }

  return $self->_handle_post($c) if $c->req->method eq 'POST';
  return $c->render(json => {error => 'Method not allowed'}, status => 405);
}

sub prepare_request ($self, $request, $context) {
  my $c = $context->controller;

  # Legacy
  my $version = _header($c, 'MCP-Protocol-Version');
  if (my $legacy = legacy_request($version, $request)) { return $context->protocol_version($legacy) }

  _mismatch('Missing MCP-Protocol-Version header') unless defined $version;
  my $expected = (($request->{params} // {})->{_meta} // {})->{+META_PROTOCOL_VERSION};
  _mismatch('MCP-Protocol-Version header does not match the request body')
    if defined $expected && $expected ne $version;

  my $method = _header($c, 'Mcp-Method');
  _mismatch('Missing Mcp-Method header')                         unless defined $method;
  _mismatch('Mcp-Method header does not match the request body') unless $method eq $request->{method};

  return                                                       unless defined(my $name = name_header($request));
  _mismatch('Mcp-Name header does not match the request body') unless _value($c, 'Mcp-Name') eq $name;
}

sub validate_tool_call ($self, $tool, $args, $context) {
  return if is_legacy($context->protocol_version);

  my $c = $context->controller;
  for my $param (@{param_headers($tool, $args)}) {
    my $name = $param->{name};
    if (defined $param->{value}) {
      _mismatch("$name header does not match the request body") unless param_matches($param, _value($c, $name));
    }
    elsif (defined _header($c, $name)) { _mismatch("Unexpected $name header") }
  }
}

sub _challenge_header ($self, %extra) {
  my @parts;
  push @parts, qq{resource_metadata="@{[$self->metadata_url]}"} if $self->metadata_url;
  push @parts, qq{error="$extra{error}"}                        if $extra{error};
  push @parts, qq{scope="$extra{scope}"}                        if defined $extra{scope};
  return 'Bearer' . (@parts ? ' ' . join(', ', @parts) : '');
}

sub _check_origin ($self, $c) {
  return 1 unless defined(my $origin = $c->req->headers->origin);
  return $origin =~ LOCAL_ORIGIN unless my $origins = $self->origins;
  return $origins->($c, $origin) ? 1 : 0 if ref $origins eq 'CODE';
  return first { $_ eq $origin } @$origins;
}

sub _finish ($c, $context, $response) {
  return undef if $context->is_cancelled;
  $context->stream(undef);

  # The status can only be changed as long as nothing has been sent
  my $status = _status($c);
  return $c->render(json => $response, status => $status) if $status != 200 && !$c->stash->{'mcp.stream'};
  return _write(_open_stream($c), $response)->finish;
}

sub _handle ($self, $data, $context) {
  warn "-- MCP Request\n@{[dumper($data)]}\n" if DEBUG;
  my $result = $self->server->handle($data, $context);
  warn "-- MCP Response\n@{[dumper($result)]}\n" if DEBUG && $result;
  return $result;
}

sub _handle_post ($self, $c) {
  my $info = $c->stash('mcp.auth') // {};

  # A response with the right status is only possible as long as there is no stream
  my @queue;
  my $context = MCP::Server::Context->new(
    controller => $c,
    principal  => $info->{principal},
    scopes     => $self->_scopes($c),
    stream     => sub ($notification) { push @queue, $notification },
    transport  => $self
  );
  return $c->render(data => '', status => 202) unless defined(my $result = $self->_handle($c->req->json, $context));

  # Subscription
  return $self->_handle_subscription($c, $result) if blessed($result) && $result->isa('MCP::Server::Subscription');

  # Async
  if (blessed($result) && $result->isa('Mojo::Promise')) {
    $self->_stream($c, $context, \@queue);
    return $result->then(sub { _finish($c, $context, $_[0]) });
  }

  # Sync
  my $status = _status($c);
  return $c->render(json => $result, status => $status) if $status != 200 || !@queue;
  $self->_stream($c, $context, \@queue);
  return _finish($c, $context, $result);
}

sub _handle_subscription ($self, $c, $subscription) {
  my $server = $self->server;
  _open_stream($c);
  $server->add_subscription($subscription->stream(sub ($message) {
    _write($c, $message);
  }));

  my $heartbeat_id;
  if (my $interval = $self->heartbeat) {
    $heartbeat_id = Mojo::IOLoop->recurring($interval => sub { $c->write_sse({comment => 'keepalive'}) });
  }

  return $c->on(
    finish => sub {
      Mojo::IOLoop->remove($heartbeat_id) if $heartbeat_id;
      $server->remove_subscription($subscription->stream(undef));
    }
  );
}

sub _header ($c, $name) {

  # Trailing whitespace is not part of the value, leading whitespace has already been removed by the parser
  my $value = $c->req->headers->header($name);
  return defined $value ? $value =~ s/[ \t]+\z//r : undef;
}

sub _mismatch ($message) { MCP::Exception->throw_error(HEADER_MISMATCH, $message, status => 400) }

sub _open_stream ($c) {
  return $c if $c->stash->{'mcp.stream'}++;
  $c->inactivity_timeout(0);
  $c->res->headers->header('X-Accel-Buffering' => 'no');
  return $c->write_sse;
}

sub _scopes ($self, $c) {
  return undef unless $self->auth;
  return ($c->stash('mcp.auth') // {})->{scopes} // [];
}

sub _status ($c) { return $c->stash('mcp.status') // 200 }

sub _stream ($self, $c, $context, $queue) {
  $c->render_later;
  $c->inactivity_timeout(0);

  # Open the stream only when there is something to send, so errors can still have the right status
  my $id;
  if (my $interval = $self->heartbeat) {
    $id = Mojo::IOLoop->recurring($interval => sub { _open_stream($c)->write_sse({comment => 'keepalive'}) });
  }
  $c->on(
    finish => sub {
      Mojo::IOLoop->remove($id)       if $id;
      $context->stream(undef)->cancel if $context->stream;
    }
  );
  my $stream = sub ($notification) { _write(_open_stream($c), $notification) };
  $context->stream($stream);
  $stream->($_) for @$queue;
}

sub _unauthorized ($self, $c) {
  my $scopes = $self->challenge_scopes;
  $c->res->headers->header(
    'WWW-Authenticate' => $self->_challenge_header(@$scopes ? (scope => join(' ', @$scopes)) : ()));
  return $c->render(json => {error => 'Unauthorized'}, status => 401);
}

sub _value ($c, $name) {
  _mismatch("Missing $name header") unless defined(my $header = _header($c, $name));
  return decode_header($header) // _mismatch("Invalid $name header");
}

sub _write ($c, $message) { return $c->write_sse({text => to_json($message)}) }

1;

=encoding utf8

=head1 NAME

MCP::Server::Transport::HTTP - HTTP transport for MCP servers

=head1 SYNOPSIS

  use MCP::Server::Transport::HTTP;

  my $http = MCP::Server::Transport::HTTP->new;

=head1 DESCRIPTION

L<MCP::Server::Transport::HTTP> is a transport for MCP (Model Context Protocol) server that uses HTTP as the
underlying transport mechanism.

Only C<POST> requests are handled; C<GET> and C<DELETE> are answered with status C<405>. The protocol is stateless,
so nothing is remembered between requests and the transport can be deployed behind a load balancer and a pre-forking
web server. Notifications that belong to a request, such as progress reports, are delivered on the response stream
of that very request, which is upgraded from C<application/json> to C<text/event-stream> whenever there is something
to deliver.

The one exception is L</"streaming">, which opts in to C<subscriptions/listen>. Long-lived notification streams
require per-process state and are therefore not compatible with pre-forking web servers.

Routing headers are validated against the JSON-RPC body before a request is dispatched, so a gateway that routes on
C<Mcp-Method>, C<Mcp-Name>, or C<Mcp-Param-*> alone can never disagree with the server about what was called.

=head1 ATTRIBUTES

L<MCP::Server::Transport::HTTP> inherits all attributes from L<MCP::Server::Transport> and implements the following
new ones.

=head2 auth

  my $cb = $http->auth;
  $http  = $http->auth(sub ($c) {...});

Optional callback to authenticate each request before it is dispatched. It receives the L<Mojolicious::Controller>
and returns a hash reference of authentication info on success, or a false value to reject the request with a
C<401> C<WWW-Authenticate> challenge. The C<scopes> and C<principal> keys of the returned hash reference are made
available to handlers as L<MCP::Server::Context/"scopes"> and L<MCP::Server::Context/"principal">. Token validation
is left to the application, so this is where you verify an OAuth 2.0 access token; when not set, requests are not
authenticated.

Scopes are compared by name. If one of your scopes includes another, return both of them.

=head2 challenge_scopes

  my $scopes = $http->challenge_scopes;
  $http      = $http->challenge_scopes(['mcp:read']);

OAuth scopes a client should request to get started, as an array reference, sent as the C<scope> parameter of the
C<WWW-Authenticate> challenge with C<401> responses. Everything else can be requested later, when a primitive needs it.
This is only a hint for clients, use L<MCP::Primitive/"scopes"> to require scopes. Defaults to no scopes.

=head2 heartbeat

  my $seconds = $http->heartbeat;
  $http       = $http->heartbeat(30);

Interval in seconds at which a keep-alive comment is sent on subscription streams, and while waiting for asynchronous
results. Defaults to C<30>; set to C<0> to disable. Useful when running behind reverse proxies that close idle
connections.

=head2 metadata_url

  my $url = $http->metadata_url;
  $http   = $http->metadata_url('https://example.com/.well-known/oauth-protected-resource');

URL of the OAuth 2.0 Protected Resource Metadata document. When set, it is included as the C<resource_metadata>
parameter of the C<WWW-Authenticate> challenge sent with C<401> and C<403> responses, so clients can discover the
authorization server. Use an absolute URL so remote clients can fetch it. See L<MCP/"Authentication and scopes">.

=head2 origins

  my $origins = $http->origins;
  $http       = $http->origins(['https://example.com']);
  $http       = $http->origins(sub ($c, $origin) {...});

Origins allowed to make browser requests, as an array reference of exact matches or a callback returning true for
an acceptable origin. Requests carrying an C<Origin> header that is not allowed are rejected with status C<403>,
which protects against DNS rebinding attacks on servers bound to localhost. Defaults to C<undef>, which accepts only
C<localhost>, C<127.0.0.1> and C<[::1]>, with any port. Requests without an C<Origin> header do not come from a web page
on another site, and are always accepted.

  # Accept every origin (only for public servers that would answer anybody anyway)
  $http->origins(sub ($c, $origin) {1});

=head2 streaming

  my $bool = $http->streaming;
  $http    = $http->streaming(1);

Enable C<subscriptions/listen>, so clients can open a long-lived stream for the C<list_changed> notifications they
ask for. Defaults to false. When enabled, the transport tracks every open stream in L</"subscriptions"> and
advertises the C<listChanged> capabilities in C<server/discover>. Progress and log notifications do not depend on
this, since they are delivered on the response stream of the request they belong to.

=head1 METHODS

L<MCP::Server::Transport::HTTP> inherits all methods from L<MCP::Server::Transport> and implements the following new
ones.

=head2 can_notify

  my $bool = $http->can_notify;

Returns true if L</"streaming"> is enabled.

=head2 handle_error

  $http->handle_error($err, $context);

Use the HTTP status of an L<MCP::Exception> object for the response, and challenge the client if it is missing scopes,
see L<MCP::Server::Transport/"handle_error">.

=head2 handle_request

  $http->handle_request(Mojolicious::Controller->new);

Handles an incoming HTTP request.

=head2 prepare_request

  $http->prepare_request($request, $context);

Throws an L<MCP::Exception> if the routing headers of the request do not match the JSON-RPC body.

=head2 validate_tool_call

  $http->validate_tool_call($tool, $args, $context);

Throws an L<MCP::Exception> if the C<Mcp-Param-*> headers of the request do not match the arguments.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
