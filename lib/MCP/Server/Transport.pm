package MCP::Server::Transport;
use Mojo::Base -base, -signatures;

has 'server';

sub can_notify ($self) {0}

sub handle_error ($self, $err, $context) { }

sub handle_notification ($self, $notification, $context) { }

sub prepare_request ($self, $request, $context) { }

sub validate_tool_call ($self, $tool, $args, $context) { }

1;

=encoding utf8

=head1 NAME

MCP::Server::Transport - Transport base class

=head1 SYNOPSIS

  package MyMCPTransport;
  use Mojo::Base 'MCP::Server::Transport';

  1;

=head1 DESCRIPTION

L<MCP::Server::Transport> is a base class for MCP (Model Context Protocol) transport implementations.

=head1 ATTRIBUTES

L<MCP::Server::Transport> implements the following attributes.

=head2 server

  my $server = $transport->server;
  $transport = $transport->server(MCP::Server->new);

The server instance that this transport is associated with.

=head1 METHODS

L<MCP::Server::Transport> implements the following methods.

=head2 can_notify

  my $bool = $transport->can_notify;

Returns true if the transport can send notifications that do not belong to a request. It will then receive
L<MCP::Server::Subscription> objects from L<MCP::Server/"handle">, which need a
L<stream|MCP::Server::Subscription/"stream"> before they are passed to L<MCP::Server/"add_subscription">. Defaults to
false.

=head2 handle_error

  $transport->handle_error($err, $context);

Called by L<MCP::Server/"handle"> with an L<MCP::Exception> object for every request that is answered with a JSON-RPC
error. Does nothing by default.

=head2 handle_notification

  $transport->handle_notification($notification, $context);

Called by L<MCP::Server/"handle"> for every notification from a client. Does nothing by default.

=head2 prepare_request

  $transport->prepare_request($request, $context);

Called by L<MCP::Server/"handle"> for every request, after its structure has been validated and before anything else
happens. Can throw an L<MCP::Exception> to reject the request. Does nothing by default.

=head2 validate_tool_call

  $transport->validate_tool_call($tool, $args, $context);

Called by L<MCP::Server/"handle"> before an L<MCP::Tool> is called. Can throw an L<MCP::Exception> to reject the call.
Does nothing by default.

=head1 SEE ALSO

L<Mojolicious>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
