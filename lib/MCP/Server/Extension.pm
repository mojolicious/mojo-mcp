package MCP::Server::Extension;
use Mojo::Base -base, -signatures;

use Carp qw(croak);

has server => undef, weak => 1;

sub register ($self) { croak 'Method "register" not implemented by subclass' }

1;

=encoding utf8

=head1 NAME

MCP::Server::Extension - Extension base class

=head1 SYNOPSIS

  package MyApp::Extension::Echo;
  use Mojo::Base 'MCP::Server::Extension', -signatures;

  sub register ($self) {
    my $server = $self->server;
    $server->extensions->{'com.example/echo'} = {};
    $server->add_method('com.example/echo' => sub ($server, $params, $context) {
      return {echo => $params->{msg}};
    });
  }

  1;

=head1 DESCRIPTION

L<MCP::Server::Extension> is an abstract base class for extensions of the Model Context Protocol, which are added to a
server with L<MCP::Server/"extension">.

An extension only uses the public API of L<MCP::Server>. It can register tools, prompts, and resources, add new protocol
methods with L<MCP::Server/"add_method">, and change what a caller gets to see with L<MCP::Server/"EVENTS">. Clients
learn about it from L<MCP::Server/"extensions">.

Note that this module is B<EXPERIMENTAL> and might change without warning!

=head1 EXTENSIONS

The following extensions are part of this distribution.

=over 2

=item * L<MCP::Server::Extension::Apps>

User interfaces for tools.

=item * L<MCP::Server::Extension::Skills>

Instructions for the model.

=back

=head1 ATTRIBUTES

L<MCP::Server::Extension> implements the following attributes.

=head2 server

  my $server = $extension->server;
  $extension = $extension->server(MCP::Server->new);

The L<MCP::Server> object this extension belongs to. Note that this attribute is weakened.

=head1 METHODS

L<MCP::Server::Extension> inherits all methods from L<Mojo::Base> and implements the following new ones.

=head2 register

  $extension->register;

Called once by L<MCP::Server/"extension">. Meant to be overloaded in a subclass.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
