package MCP::Client::Exception;
use Mojo::Base 'Mojo::Exception', -signatures;

has [qw(code data status)];

sub to_string ($self) {
  my $str  = $self->SUPER::to_string;
  my $code = $self->code;
  return defined $code ? "Error $code: $str" : $str;
}

1;

=encoding utf8

=head1 NAME

MCP::Client::Exception - Exceptions thrown by the client

=head1 SYNOPSIS

  use MCP::Client;

  my $client = MCP::Client->new;
  my $result = eval { $client->call_tool('echo') };
  if (my $err = $@) { say $err->code // 'No JSON-RPC error' }

=head1 DESCRIPTION

L<MCP::Client::Exception> is thrown by L<MCP::Client> if a request fails.

These exceptions are deliberately not L<MCP::Exception> objects, which L<MCP::Server> passes on to the caller. A tool
that uses a client would otherwise reveal the errors of other servers.

=head1 ATTRIBUTES

L<MCP::Client::Exception> inherits all attributes from L<Mojo::Exception> and implements the following new ones.

=head2 code

  my $code = $err->code;
  $err     = $err->code(-32602);

Code of the JSON-RPC error the server has answered with, or C<undef> if the request failed for another reason.

=head2 data

  my $data = $err->data;
  $err     = $err->data({supported => ['2026-07-28']});

Additional data of the JSON-RPC error, if there was any.

=head2 status

  my $status = $err->status;
  $err       = $err->status(401);

HTTP status code of a response that did not contain a JSON-RPC message, or C<undef> if there was none.

=head1 METHODS

L<MCP::Client::Exception> inherits all methods from L<Mojo::Exception> and implements the following new ones.

=head2 to_string

  my $str = $err->to_string;

Render exception, with the L</"code"> of JSON-RPC errors.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
