package MCP::Server::Transport;
use Mojo::Base -base, -signatures;

has 'server';

sub notifications ($self) {1}

sub validate_tool_call ($self, $tool, $args, $context) {undef}

1;

=encoding utf8

=head1 NAME

MCP:Transport - Transport base class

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

=head2 notifications

  my $bool = $transport->notifications;

True when the transport can push server-to-client notifications outside an in-flight response.

=head2 validate_tool_call

  my $message = $transport->validate_tool_call($tool, $args, $context);

Returns an error message if the transport has a reason to reject a tool call, such as headers that do not match the
arguments. Always returns C<undef> by default.

=head1 SEE ALSO

L<Mojolicious>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
