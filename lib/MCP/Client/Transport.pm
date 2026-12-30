package MCP::Client::Transport;
use Mojo::Base -base, -signatures;

use Carp qw(croak);

sub cancel ($self, $id) { croak 'Method "cancel" not implemented by subclass' }

sub send_p ($self, $message, $cb, $options = {}) { croak 'Method "send_p" not implemented by subclass' }

1;

=encoding utf8

=head1 NAME

MCP::Client::Transport - Transport base class for clients

=head1 SYNOPSIS

  package MyMCPTransport;
  use Mojo::Base 'MCP::Client::Transport', -signatures;

  sub cancel ($self, $id) { ... }

  sub send_p ($self, $message, $cb, $options = {}) { ... }

=head1 DESCRIPTION

L<MCP::Client::Transport> is an abstract base class for transports used by L<MCP::Client>, such as
L<MCP::Client::Transport::HTTP>, L<MCP::Client::Transport::Memory> and L<MCP::Client::Transport::Stdio>.

=head1 METHODS

L<MCP::Client::Transport> inherits all methods from L<Mojo::Base> and implements the following new ones.

=head2 cancel

  $transport->cancel($id);

Tell the server that the response for the JSON-RPC request with this id is no longer needed, and resolve its promise
with C<undef>. Has to be ignored if there is no such request. Meant to be overloaded in a subclass.

=head2 send_p

  my $promise = $transport->send_p($message, sub ($notification) {...});
  my $promise = $transport->send_p($message, sub ($notification) {...}, {tool => MCP::Tool->new});

Send a JSON-RPC request or notification to the server. Meant to be overloaded in a subclass.

Returns a L<Mojo::Promise> object that is resolved with the JSON-RPC response, including error responses, or C<undef> if
there will be none. It is rejected with a L<MCP::Client::Exception> object if the transport failed.

The callback has to be called for every notification that belongs to the request, and might call L</"cancel">.

These options are currently available:

=over 2

=item tool

  tool => MCP::Tool->new

Definition of the tool for C<tools/call> requests, if it is known.

=back

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
