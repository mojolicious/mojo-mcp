package MCP::Client::Transport::Memory;
use Mojo::Base 'MCP::Client::Transport', -signatures;

use MCP::Server::Context;
use Mojo::JSON qw(from_json to_json);
use Mojo::Promise;
use Scalar::Util qw(blessed);

# The other end of the connection
package MCP::Client::Transport::Memory::_Server {
  use Mojo::Base 'MCP::Server::Transport', -signatures;

  sub can_notify ($self) {1}
}

has 'server';

sub cancel ($self, $id) {
  return unless my $request = delete $self->{pending}{$id};
  $request->{cancel}->();
  $request->{promise}->resolve(undef);
}

sub send_p ($self, $message, $cb, $tool = undef) {
  my $server  = $self->server;
  my $promise = Mojo::Promise->new;
  my $id      = $message->{id} // '';

  my $stream  = sub ($notification) { $cb->(_copy($notification)) };
  my $peer    = MCP::Client::Transport::Memory::_Server->new(server => $server);
  my $context = MCP::Server::Context->new(stream => $stream, transport => $peer);
  my $request = $self->{pending}{$id} = {cancel => sub { $context->cancel }, promise => $promise};

  my $finish = sub ($response) {
    delete $self->{pending}{$id};
    $promise->resolve(_copy($response));
  };
  my $response = $server->handle(_copy($message), $context);
  if    (!blessed $response)              { $finish->($response) }
  elsif ($response->isa('Mojo::Promise')) { $response->then($finish) }
  else {
    $request->{cancel} = sub { $server->remove_subscription($response->stream(undef)) };
    $server->add_subscription($response->stream($stream));
  }
  return $promise;
}

# Both sides should only see what would survive a real connection
sub _copy ($message) { return from_json(to_json($message)) }

1;

=encoding utf8

=head1 NAME

MCP::Client::Transport::Memory - In-memory transport for clients

=head1 SYNOPSIS

  use MCP::Client;
  use MCP::Server;

  my $server = MCP::Server->new;
  $server->tool(name => 'hello', code => sub ($tool, $args) {'Hello!'});

  my $client = MCP::Client->new(server => $server);
  say $client->call_tool('hello')->{content}[0]{text};

=head1 DESCRIPTION

L<MCP::Client::Transport::Memory> connects L<MCP::Client> directly to a L<MCP::Server> object in the same process, which
is the easiest way to test a server. Everything specific to HTTP, such as authentication and scopes, is not available.

=head1 ATTRIBUTES

L<MCP::Client::Transport::Memory> implements the following attributes.

=head2 server

  my $server = $memory->server;
  $memory    = $memory->server(MCP::Server->new);

The L<MCP::Server> object to send requests to.

=head1 METHODS

L<MCP::Client::Transport::Memory> inherits all methods from L<MCP::Client::Transport> and implements the following new
ones.

=head2 cancel

  $memory->cancel($id);

Cancel a request that is handled asynchronously, see L<MCP::Client::Transport/"cancel">.

=head2 send_p

  my $promise = $memory->send_p($message, sub ($notification) {...});

Pass a JSON-RPC message to L</"server">, see L<MCP::Client::Transport/"send_p">. The message is handled before this
method returns, unless the server does so asynchronously.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
