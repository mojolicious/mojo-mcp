package MCP::Tool;
use Mojo::Base 'MCP::Primitive', -signatures;

use Carp qw(croak);
use JSON::Schema::Tiny;
use List::Util qw(sum0);
use Mojo::JSON qw(false to_json true);
use Mojo::Util qw(b64_encode);

use constant DIALECTS => (
  'http://json-schema.org/draft-07/schema#',
  'https://json-schema.org/draft/2019-09/schema',
  'https://json-schema.org/draft/2020-12/schema'
);

has annotations      => sub { {} };
has code             => sub { die 'Tool code not implemented' };
has description      => 'Generic MCP tool';
has input_schema     => sub { {type => 'object'} };
has max_schema_depth => 50;
has name             => 'tool';
has 'output_schema';

sub audio_result ($self, $audio, $options = {}) {
  my $mime_type = $self->_options($options)->{mime_type} // 'audio/wav';
  return _result({type => 'audio', data => b64_encode($audio, ''), mimeType => $mime_type}, $options);
}

sub call ($self, $args, $context) { return $self->_call($context, $args) }

sub entry ($self) {
  my $info = {name => $self->name, description => $self->description, inputSchema => $self->input_schema};
  if (my $output_schema = $self->output_schema) { $info->{outputSchema} = $output_schema }
  return $self->_entry($info, annotations => $self->annotations);
}

sub header_params ($self) { return $self->{header_params} //= _header_params($self->input_schema) }

sub image_result ($self, $image, $options = {}) {
  my $mime_type = $self->_options($options)->{mime_type} // 'image/png';
  return _result({type => 'image', data => b64_encode($image, ''), mimeType => $mime_type}, $options);
}

sub resource_link_result ($self, $uri, $options = {}) {
  $self->_options($options);
  my $content = {
    type        => 'resource_link',
    uri         => $uri,
    name        => $options->{name}        // '',
    description => $options->{description} // '',
    mimeType    => $options->{mime_type}   // 'text/plain'
  };
  return _result($content, $options);
}

sub resource_result ($self, $uri, $data, $options = {}) {
  my $binary    = $self->_options($options)->{binary};
  my $mime_type = $options->{mime_type} // ($binary ? 'application/octet-stream' : 'text/plain');
  my %content   = $binary ? (blob => b64_encode($data, '')) : (text => $self->_text($data));
  return _result({type => 'resource', resource => {uri => $uri, mimeType => $mime_type, %content}}, $options);
}

sub structured_result ($self, $data, $options = {}) {
  return $self->text_result('Structured content does not match the output schema', {is_error => 1})
    unless $self->_options($options)->{is_error} || $self->validate_output($data);
  return {%{$self->text_result(to_json($data), $options)}, structuredContent => $data};
}

sub text_result ($self, $text, $options = {}) {
  $self->_options($options);
  return _result({type => 'text', text => $self->_text($text)}, $options);
}

sub validate_header_params ($self) {
  my $params = $self->header_params;
  return 0 if @$params != _count_headers($self->input_schema);

  my %seen;
  for my $param (@$params) {
    return 0 unless $param->{name} =~ /^[!#\$%&'*+\-.^_`|~0-9A-Za-z]+\z/;
    return 0 unless $param->{type} =~ /^(?:boolean|integer|string)\z/;
    return 0 if $seen{lc $param->{name}}++;
  }

  return 1;
}

sub validate_input ($self, $args) {
  my $schema    = $self->input_schema;
  my $validator = $self->{input_validator} //= $self->_validator($schema);
  return $validator->evaluate($args, $schema) ? 1 : 0;
}

sub validate_output ($self, $data) {
  return 1 unless my $schema = $self->output_schema;
  my $validator = $self->{output_validator} //= $self->_validator($schema);
  return $validator->evaluate($data, $schema) ? 1 : 0;
}

sub _count_headers ($schema) {
  return sum0 map { _count_headers($_) } @$schema if ref $schema eq 'ARRAY';
  return 0 unless ref $schema eq 'HASH';

  # A reference is the schema of a property that happens to have the same name
  my $header = $schema->{'x-mcp-header'};
  return (defined $header && !ref $header ? 1 : 0) + sum0 map { _count_headers($_) } values %$schema;
}

sub _header_params ($schema, $path = []) {
  return [] unless ref $schema eq 'HASH' && ref(my $properties = $schema->{properties}) eq 'HASH';

  my @params;
  for my $key (sort keys %$properties) {
    next unless ref(my $property = $properties->{$key}) eq 'HASH';
    my @next = (@$path, $key);
    push @params, {name => $property->{'x-mcp-header'}, path => \@next, type => _header_type($property->{type})}
      if defined $property->{'x-mcp-header'};
    push @params, @{_header_params($property, \@next)};
  }

  return \@params;
}

sub _header_type ($type) {
  my @types = grep { $_ ne 'null' } ref $type eq 'ARRAY' ? @$type : $type // ();
  return @types == 1 ? $types[0] : '';
}

sub _result ($content, $options) {
  $content->{annotations} = $options->{annotations} if $options->{annotations};
  return {content => [$content], isError => $options->{is_error} ? true : false};
}

sub _type_check ($self, $result) {
  return $result if ref $result eq 'HASH' && (ref $result->{content} eq 'ARRAY' || exists $result->{resultType});
  return $self->output_schema ? $self->structured_result($result) : $self->text_result($result);
}

sub _validator ($self, $schema) {
  my %options = (boolean_result => 1, max_depth => $self->max_schema_depth);
  if (my $dialect = ref $schema eq 'HASH' ? $schema->{'$schema'} : undef) {
    croak qq{Unsupported JSON Schema dialect "$dialect"} unless grep { $_ eq $dialect } DIALECTS;
  }
  else { $options{specification_version} = 'draft2020-12' }
  return JSON::Schema::Tiny->new(%options);
}

1;

=encoding utf8

=head1 NAME

MCP::Tool - Tool container

=head1 SYNOPSIS

  use MCP::Tool;

  my $tool = MCP::Tool->new;

=head1 DESCRIPTION

L<MCP::Tool> is a container for tools to be called. Arguments and structured content are validated with
L<JSON::Schema::Tiny>, which covers JSON Schema 2020-12, 2019-09, and draft-07, but only partially implements
C<$id>, C<$dynamicRef>, and C<$dynamicAnchor>.

=head1 ATTRIBUTES

L<MCP::Tool> implements the following attributes.

=head2 annotations

  my $annotations = $tool->annotations;
  $tool           = $tool->annotations({title => '...'});

Optional annotations for the tool which provide additional metadata about the tool behavior.

=head2 code

  my $code = $tool->code;
  $tool    = $tool->code(sub { ... });

Tool code. Everything that is not already a result, such as one from L</"text_result">, is turned into one. That is
structured content if there is an L</"output_schema">, and text otherwise, with hash and array references encoded as
JSON.

If the code throws an exception, it is reported to L<MCP::Server/"log">, and the model is only told that the tool
failed. L<MCP::Exception> objects are answered with a JSON-RPC error instead.

=head2 description

  my $description = $tool->description;
  $tool           = $tool->description('A brief description of the tool');

Description of the tool.

=head2 input_schema

  my $schema = $tool->input_schema;
  $tool      = $tool->input_schema({type => 'object', properties => {foo => {type => 'string'}}});

JSON schema for validating input arguments. Schemas without a C<$schema> keyword are interpreted as JSON Schema
2020-12, the default dialect of the Model Context Protocol; schemas with one are interpreted as the dialect it
names, which has to be one of 2020-12, 2019-09, or draft-07. Any other dialect is an error.

Properties may carry an C<x-mcp-header> keyword, naming the HTTP header a client has to mirror the argument in, for
the benefit of gateways that route on headers alone. See L</"header_params">.

=head2 max_schema_depth

  my $depth = $tool->max_schema_depth;
  $tool     = $tool->max_schema_depth(10);

How many levels deep validation may descend into a schema before it is aborted, which bounds the work a deeply
nested or recursive schema can cause. Defaults to C<50>.

=head2 name

  my $name = $tool->name;
  $tool    = $tool->name('my_tool');

Name of the tool.

=head2 output_schema

  my $schema = $tool->output_schema;
  $tool      = $tool->output_schema({type => 'object', properties => {foo => {type => 'string'}}});

JSON schema for validating output results, interpreted with the same dialect rules as L</"input_schema">.

=head1 METHODS

L<MCP::Tool> inherits all methods from L<MCP::Primitive> and implements the following new ones.

=head2 audio_result

  my $result = $tool->audio_result($bytes, $options);

Returns an audio result in the expected format.

These options are currently available:

=over 2

=item annotations

  annotations => {audience => ['user']}

Annotations for the audio.

=item is_error

  is_error => 1

Mark the result as an error.

=item mime_type

  mime_type => 'audio/wav'

Specifies the MIME type of the audio, defaults to C<audio/wav>.

=back

=head2 call

  my $result = $tool->call($args, $context);

Calls the tool with the given arguments and context, returning a result. The result can be a promise or a direct value.

=head2 entry

  my $entry = $tool->entry;

The entry for this tool in the C<tools/list> result.

=head2 header_params

  my $params = $tool->header_params;

All properties of L</"input_schema"> annotated with C<x-mcp-header>, as an array reference of hash references with
C<name>, C<path> and C<type> keys, where C<null> is left out of nullable types. Only properties reachable from the
schema root through a chain of C<properties> keys are considered, since the protocol forbids C<x-mcp-header> anywhere
else. The result is cached after the first call.

=head2 image_result

  my $result = $tool->image_result($bytes, $options);

Returns an image result in the expected format.

These options are currently available:

=over 2

=item annotations

  annotations => {audience => ['user']}

Annotations for the image.

=item is_error

  is_error => 1

Mark the result as an error.

=item mime_type

  mime_type => 'image/png'

Specifies the MIME type of the image, defaults to C<image/png>.

=back

=head2 resource_link_result

  my $result = $tool->resource_link_result($uri, $options);

Returns a resource link result in the expected format.

These options are currently available:

=over 2

=item annotations

  annotations => {audience => ['user']}

Annotations for the resource link.

=item description

  description => 'A brief description of the resource'

Description of the resource.

=item is_error

  is_error => 1

Mark the result as an error.

=item mime_type

  mime_type => 'text/x-perl'

Specifies the MIME type of the resource, defaults to C<text/plain>.

=item name

  name => 'Resource Name'

Name of the resource.

=back

=head2 resource_result

  my $result = $tool->resource_result($uri, $text, $options);
  my $result = $tool->resource_result($uri, $bytes, {binary => 1});

Returns a result with the content of a resource in the expected format.

These options are currently available:

=over 2

=item annotations

  annotations => {audience => ['user']}

Annotations for the resource.

=item binary

  binary => 1

The content is bytes instead of text.

=item is_error

  is_error => 1

Mark the result as an error.

=item mime_type

  mime_type => 'text/html'

Specifies the MIME type of the resource, defaults to C<text/plain>, or C<application/octet-stream> for bytes.

=back

=head2 structured_result

  my $result = $tool->structured_result({foo => 'bar'});
  my $result = $tool->structured_result({foo => 'bar'}, $options);

Returns a structured result in the format of L</"output_schema">, with the same options as L</"text_result">. Data that
does not match L</"output_schema"> is turned into an error result instead, unless it is already marked as an error.

=head2 text_result

  my $result = $tool->text_result('Some text');
  my $result = $tool->text_result('Not found', {is_error => 1});

Returns a text result in the expected format. Hash and array references are encoded as JSON.

These options are currently available:

=over 2

=item annotations

  annotations => {audience => ['user']}

Annotations for the text.

=item is_error

  is_error => 1

Mark the result as an error.

=back

=head2 validate_header_params

  my $bool = $tool->validate_header_params;

Validates the C<x-mcp-header> annotations in L</"input_schema">. Returns true if they are valid. Names have to be
unique and valid in HTTP headers, and only properties of type C<boolean>, C<integer>, or C<string> that are listed in
L</"header_params"> may be annotated.

=head2 validate_input

  my $bool = $tool->validate_input($args);

Validates the input arguments against L</"input_schema">. Returns true if they are valid. References are only
resolved as JSON pointers into the schema itself, so a C<$ref> to a remote schema is never fetched over the network
and simply fails validation.

=head2 validate_output

  my $bool = $tool->validate_output($data);

Validates structured content against L</"output_schema">. Returns true if it is valid, or if the tool has no
output schema.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
