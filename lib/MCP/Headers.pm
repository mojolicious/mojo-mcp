package MCP::Headers;
use Mojo::Base 'Exporter', -signatures;

use Mojo::Util   qw(b64_decode b64_encode decode encode);
use Scalar::Util qw(looks_like_number);

use constant NAMES => {'prompts/get' => 'name', 'resources/read' => 'uri', 'tools/call' => 'name'};

our @EXPORT_OK = qw(decode_header encode_header name_header param_headers param_matches);

sub decode_header ($value) {
  return $value =~ /^[\t\x20-\x7e]*\z/ ? $value : undef unless $value =~ /^=\?base64\?(.*)\?=\z/s;

  # The decoder ignores invalid characters and missing padding
  my $bytes = b64_decode(my $encoded = $1);
  return b64_encode($bytes, '') eq $encoded ? decode('UTF-8', $bytes) : undef;
}

sub encode_header ($value) {
  return $value if $value =~ /^[\x20-\x7e]*\z/ && $value !~ /^\x20|\x20\z|^=\?base64\?.*\?=\z/;
  return '=?base64?' . b64_encode(encode('UTF-8', $value), '') . '?=';
}

sub name_header ($request) {
  return undef unless my $key = NAMES->{$request->{method} // ''};
  return ($request->{params} // {})->{$key} // '';
}

sub param_headers ($tool, $args) {
  my @headers;
  for my $param (@{$tool->header_params}) {
    my $value = $args;
    $value = ref $value eq 'HASH' ? $value->{$_} : undef for @{$param->{path}};
    my $type = $param->{type};
    push @headers, {name => "Mcp-Param-$param->{name}", type => $type, value => _format($type, $value)};
  }
  return \@headers;
}

sub param_matches ($param, $header) {
  my ($type, $value) = @$param{qw(type value)};
  return 1 if $header eq $value;
  return $type eq 'integer' && looks_like_number($header) && looks_like_number($value) && $header == $value ? 1 : 0;
}

sub _format ($type, $value) {

  # References to scalars are booleans too, see Mojo::JSON
  $value = $$value if ref $value eq 'SCALAR';

  # Arrays and objects are never valid here, which is for the schema validation to report
  return undef if !defined $value || (ref $value && ref $value ne 'JSON::PP::Boolean');
  return $type eq 'boolean' ? $value ? 'true' : 'false' : "$value";
}

1;

=encoding utf8

=head1 NAME

MCP::Headers - Mcp-* header format

=head1 SYNOPSIS

  use MCP::Headers qw(decode_header encode_header);

  my $header = encode_header('I ♥ Perl');
  my $value  = decode_header($header);

=head1 DESCRIPTION

L<MCP::Headers> implements the format of the C<Mcp-Name> and C<Mcp-Param-*> headers, which repeat parts of a JSON-RPC
request for gateways. It is shared by L<MCP::Client::Transport::HTTP> and L<MCP::Server::Transport::HTTP>.

=head1 FUNCTIONS

L<MCP::Headers> implements the following functions, which can be imported individually.

=head2 decode_header

  my $value = decode_header($header);

Decode a header value, returns C<undef> if it is invalid.

=head2 encode_header

  my $header = encode_header($value);

Encode a header value, with Base64 if it contains anything that is not safe to use in a header.

=head2 name_header

  my $value = name_header($request);

The value of the C<Mcp-Name> header for a JSON-RPC request, not encoded yet, or C<undef> if the method does not use one.

=head2 param_headers

  my $params = param_headers($tool, $args);

The C<Mcp-Param-*> headers for calling an L<MCP::Tool> with these arguments, as an array reference of hash references
with C<name>, C<type>, and C<value>. Values are not encoded yet, and C<undef> if there must be no such header.

=head2 param_matches

  my $bool = param_matches($param, $value);

Compare one of the L</"param_headers"> with a decoded header value.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
