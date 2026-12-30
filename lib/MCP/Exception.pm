package MCP::Exception;
use Mojo::Base 'Mojo::Exception', -signatures;

use MCP::Constants qw(INTERNAL_ERROR);

has code => INTERNAL_ERROR;
has [qw(data scopes status)];

sub throw_error ($class, $code, $message, %attrs) {
  my $self = $class->new($message)->code($code);
  $self->$_($attrs{$_}) for keys %attrs;
  die $self;
}

1;

=encoding utf8

=head1 NAME

MCP::Exception - Protocol error

=head1 SYNOPSIS

  use MCP::Constants qw(INVALID_PARAMS);
  use MCP::Exception;

  MCP::Exception->throw_error(INVALID_PARAMS, 'No such project');

=head1 DESCRIPTION

L<MCP::Exception> is an exception that L<MCP::Server> answers with a JSON-RPC error, instead of hiding it behind an
internal error like all others. The message is sent to the client, so it should not contain anything confidential.

Primitives can throw it too, but errors a model could do something about are better returned as a normal result, such as
with L<MCP::Tool/"text_result">.

=head1 ATTRIBUTES

L<MCP::Exception> inherits all attributes from L<Mojo::Exception> and implements the following new ones.

=head2 code

  my $code = $e->code;
  $e       = $e->code(-32602);

JSON-RPC error code, defaults to C<INTERNAL_ERROR>. See L<MCP::Constants> for others.

=head2 data

  my $data = $e->data;
  $e       = $e->data({foo => 'bar'});

Additional information for the client.

=head2 scopes

  my $scopes = $e->scopes;
  $e         = $e->scopes(['mcp:write']);

OAuth scopes the client would need for this request, sent as a challenge by L<MCP::Server::Transport::HTTP>.

=head2 status

  my $status = $e->status;
  $e         = $e->status(400);

HTTP status for the response, if the specification requires a specific one.

=head1 METHODS

L<MCP::Exception> inherits all methods from L<Mojo::Exception> and implements the following new ones.

=head2 throw_error

  MCP::Exception->throw_error($code, $message);
  MCP::Exception->throw_error($code, $message, data => {foo => 'bar'}, status => 400);

Throw an exception with this code and message.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
