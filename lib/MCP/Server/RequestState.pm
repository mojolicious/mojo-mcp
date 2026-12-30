package MCP::Server::RequestState;
use Mojo::Base -base, -signatures;

use Carp             qw(croak);
use Crypt::Mac::HMAC qw(hmac);
use Crypt::Misc      qw(slow_eq);
use Mojo::JSON       qw(decode_json encode_json);
use Mojo::Util       qw(b64_decode b64_encode);

has 'secret';
has timeout => 300;

sub seal ($self, $data, $binding = '') {
  my $payload = b64_encode(encode_json({data => $data, expires => time + $self->timeout}), '');
  return "$payload." . $self->_sign($payload, $binding);
}

sub unseal ($self, $string, $binding = '') {
  return undef unless my ($payload, $signature) = $string =~ /^([^.]+)\.([^.]+)\z/;
  return undef unless slow_eq($signature, $self->_sign($payload, $binding));
  my $sealed = decode_json(b64_decode($payload));
  return $sealed->{expires} > time ? $sealed->{data} : undef;
}

sub _sign ($self, $payload, $binding) {
  croak 'No secret for request state' unless length(my $secret = $self->secret // '');
  return b64_encode(hmac('SHA256', $secret, "$payload.$binding"), '');
}

1;

=encoding utf8

=head1 NAME

MCP::Server::RequestState - Tamper proof state for multi round-trip requests

=head1 SYNOPSIS

  use MCP::Server::RequestState;

  my $state  = MCP::Server::RequestState->new(secret => 's3cret');
  my $sealed = $state->seal({step => 2}, 'alice');
  my $data   = $state->unseal($sealed, 'alice');

=head1 DESCRIPTION

L<MCP::Server::RequestState> protects the data passed to L<MCP::Primitive/"input_required"> while it travels through the
client. It is used by L<MCP::Server>, so there is usually no need to use this class directly.

The data is authenticated with HMAC-SHA256, but not encrypted, so the client can read it.

=head1 ATTRIBUTES

L<MCP::Server::RequestState> implements the following attributes.

=head2 secret

  my $secret = $state->secret;
  $state     = $state->secret($bytes);

Key used to authenticate the data.

=head2 timeout

  my $seconds = $state->timeout;
  $state      = $state->timeout(60);

How long sealed data stays valid in seconds, defaults to C<300>.

=head1 METHODS

L<MCP::Server::RequestState> inherits all methods from L<Mojo::Base> and implements the following new ones.

=head2 seal

  my $sealed = $state->seal({step => 2});
  my $sealed = $state->seal({step => 2}, $binding);

Serialize a data structure into an opaque string. The optional binding is a string of bytes describing what the data may
be used for, and is not part of the result.

=head2 unseal

  my $data = $state->unseal($sealed);
  my $data = $state->unseal($sealed, $binding);

Verify a string and return the original data structure, or C<undef> if it was tampered with, has expired, or was sealed
with a different binding.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
