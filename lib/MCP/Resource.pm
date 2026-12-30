package MCP::Resource;
use Mojo::Base 'MCP::Primitive', -signatures;

use MCP::Constants qw(INVALID_PARAMS);
use MCP::Exception;
use Mojo::Util qw(b64_encode);

has annotations => sub { {} };
has code        => sub { die 'Resource code not implemented' };
has description => 'Generic MCP resource';
has mime_type   => 'text/plain';
has name        => 'resource';
has 'size';
has uri => 'file://unknown';

sub binary_resource ($self, $data) { return $self->_contents(blob => b64_encode($data, '')) }

sub call ($self, $context) { return $self->_call($context) }

sub entry ($self) {
  my $info     = {uri => $self->uri, name => $self->name, mimeType => $self->mime_type};
  my %optional = (annotations => $self->annotations, description => $self->description, size => $self->size);
  return $self->_entry($info, %optional);
}

sub text_resource ($self, $text) { return $self->_contents(text => $self->_text($text)) }

sub _contents ($self, %contents) {
  my $meta = $self->meta;
  $contents{_meta} = $meta if keys %$meta;
  return {contents => [{%contents, uri => $self->uri, mimeType => $self->mime_type}]};
}

sub _type_check ($self, $result) {
  MCP::Exception->throw_error(INVALID_PARAMS, 'Resource not found') unless defined $result;
  return $result if ref $result eq 'HASH' && (ref $result->{contents} eq 'ARRAY' || exists $result->{resultType});
  return $self->text_resource($result);
}

1;

=encoding utf8

=head1 NAME

MCP::Resource - Resource container

=head1 SYNOPSIS

  use MCP::Resource;

  my $resource = MCP::Resource->new;

=head1 DESCRIPTION

L<MCP::Resource> is a container for resources.

=head1 ATTRIBUTES

L<MCP::Resource> implements the following attributes.

=head2 annotations

  my $annotations = $resource->annotations;
  $resource       = $resource->annotations({audience => ['user'], priority => 0.8});

Optional annotations for the resource, telling clients who it is for, how important it is, and when it was last
modified.

=head2 code

  my $code  = $resource->code;
  $resource = $resource->code(sub { ... });

Resource code. Returning C<undef> tells the client that the resource was not found.

=head2 description

  my $description = $resource->description;
  $resource       = $resource->description('A brief description of the resource');

Description of the resource.

=head2 mime_type

  my $mime_type = $resource->mime_type;
  $resource     = $resource->mime_type('text/plain');

MIME type of the resource.

=head2 name

  my $name  = $resource->name;
  $resource = $resource->name('my_resource');

Name of the resource.

=head2 size

  my $size  = $resource->size;
  $resource = $resource->size(1024);

Size of the resource in bytes, if known.

=head2 uri

  my $uri  = $resource->uri;
  $resource = $resource->uri('file:///path/to/resource.txt');

URI of the resource.

=head1 METHODS

L<MCP::Resource> inherits all methods from L<MCP::Primitive> and implements the following new ones.

=head2 binary_resource

  my $result = $resource->binary_resource($data);

Returns a binary resource in the expected format.

=head2 call

  my $result = $resource->call($context);

Calls the resource with context, returning a result. The result can be a promise or a direct value. Throws an
L<MCP::Exception> if L</"code"> returned C<undef>, because the resource was not found.

=head2 entry

  my $entry = $resource->entry;

The entry for this resource in the C<resources/list> result.

=head2 text_resource

  my $result = $resource->text_resource('Some text');

Returns a text resource in the expected format. Hash and array references are encoded as JSON.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
