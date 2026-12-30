package MCP::Client::Transport::HTTP;
use Mojo::Base 'MCP::Client::Transport', -signatures;

use MCP::Client::Exception;
use MCP::Constants qw(META_PROTOCOL_VERSION PROTOCOL_VERSION);
use MCP::Headers   qw(encode_header name_header param_headers);
use Mojo::IOLoop;
use Mojo::JSON qw(from_json);
use Mojo::Promise;
use Mojo::UserAgent;

has headers => sub { {} };
has ua      => sub { Mojo::UserAgent->new(inactivity_timeout => 0) };
has url     => 'http://localhost:3000/mcp';

sub cancel ($self, $id) { $self->_finish($id, undef) }

sub send_p ($self, $message, $cb, $options = {}) {
  my $ua = $self->ua;
  my $tx = $ua->build_tx(POST => $self->url => $self->_headers($message, $options->{tool}) => json => $message);

  my $promise = Mojo::Promise->new;
  my $id      = $message->{id} // '';
  $self->{pending}{$id} = {promise => $promise, tx => $tx} if length $id;
  $tx->res->content->on(
    sse => sub ($content, $event = undef) {
      return unless $self->{pending}{$id} && $event && $event->{text};
      return unless ref(my $received = eval { from_json($event->{text}) }) eq 'HASH';
      if (($received->{id} // '') eq $id) { $self->_finish($id, $received) }
      else                                { $cb->($received) }
    }
  );

  $ua->start(
    $tx => sub ($ua, $tx) {
      delete $self->{pending}{$id};
      eval { $promise->resolve(_response($tx)); 1 } or $promise->reject($@);
    }
  );
  return $promise;
}

sub _finish ($self, $id, $response) {
  return unless my $request = delete $self->{pending}{$id};
  $request->{promise}->resolve($response);

  # The server might keep the stream open, and the error is only noticed if there is more to read
  my $tx = $request->{tx};
  $tx->res->error({message => 'Interrupted'});
  Mojo::IOLoop->next_tick(sub { Mojo::IOLoop->remove($tx->connection) if $tx->connection && !$tx->is_finished });
}

sub _headers ($self, $message, $tool) {
  my $params  = $message->{params};
  my $headers = {
    %{$self->headers},
    Accept                 => 'application/json, text/event-stream',
    'Content-Type'         => 'application/json',
    'MCP-Protocol-Version' => ($params->{_meta} // {})->{+META_PROTOCOL_VERSION} // PROTOCOL_VERSION,
    'Mcp-Method'           => $message->{method}
  };
  if (defined(my $name = name_header($message))) { $headers->{'Mcp-Name'} = encode_header($name) }

  my @params = $tool ? grep { defined $_->{value} } @{param_headers($tool, $params->{arguments})} : ();
  return {%$headers, map { $_->{name} => encode_header($_->{value}) } @params};
}

sub _response ($tx) {
  my $json = $tx->res->json;
  return $json unless my $err = $tx->error;

  # Protocol errors can have an error status too
  return $json if ref $json eq 'HASH' && ref $json->{error} eq 'HASH' && $json->{error}{code};
  die MCP::Client::Exception->new("$err->{code} response: $err->{message}")->status($err->{code}) if $err->{code};
  die MCP::Client::Exception->new("Connection error: $err->{message}");
}

1;

=encoding utf8

=head1 NAME

MCP::Client::Transport::HTTP - HTTP transport for clients

=head1 SYNOPSIS

  use MCP::Client;

  my $client = MCP::Client->new(url => 'http://localhost:3000/mcp');
  $client->transport->headers({Authorization => 'Bearer abc123'});

=head1 DESCRIPTION

L<MCP::Client::Transport::HTTP> is the Streamable HTTP transport for L<MCP::Client>, and the default.

=head1 ATTRIBUTES

L<MCP::Client::Transport::HTTP> implements the following attributes.

=head2 headers

  my $headers = $http->headers;
  $http       = $http->headers({Authorization => 'Bearer abc123'});

Extra HTTP headers to send with every request, as a hash reference. Useful for passing an C<Authorization> header to
an MCP server that requires OAuth bearer authentication. Defaults to an empty hash reference.

=head2 ua

  my $ua = $http->ua;
  $http  = $http->ua(Mojo::UserAgent->new);

The user agent used for making HTTP requests, defaults to a L<Mojo::UserAgent> object without an inactivity timeout,
since there already is L<MCP::Client/"request_timeout">. The timeouts of your own user agent apply in addition to that.

=head2 url

  my $url = $http->url;
  $http   = $http->url('http://localhost:3000/mcp');

The URL of the MCP server, defaults to C<http://localhost:3000/mcp>.

=head1 METHODS

L<MCP::Client::Transport::HTTP> inherits all methods from L<MCP::Client::Transport> and implements the following new
ones.

=head2 cancel

  $http->cancel($id);

Close the connection of a request, see L<MCP::Client::Transport/"cancel">.

=head2 send_p

  my $promise = $http->send_p($message, sub ($notification) {...});

Send a JSON-RPC message with a C<POST> request, see L<MCP::Client::Transport/"send_p">.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
