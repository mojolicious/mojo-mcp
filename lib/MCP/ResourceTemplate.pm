package MCP::ResourceTemplate;
use Mojo::Base 'MCP::Primitive', -signatures;

use MCP::Resource;
use MCP::URITemplate;

has annotations => sub { {} };
has code        => sub { die 'Resource template code not implemented' };
has description => 'Generic MCP resource template';
has 'mime_type';
has name         => 'resource_template';
has uri_template => 'file:///{path}';

sub entry ($self) {
  my $info = {uriTemplate => $self->uri_template, name => $self->name, description => $self->description};
  return $self->_entry($info, annotations => $self->annotations, mimeType => $self->mime_type);
}

sub match ($self, $uri) {
  return undef unless my $args = $self->_pattern->match($uri);

  my $code = $self->code;
  return MCP::Resource->new(
    cache_scope => $self->cache_scope,
    cache_ttl   => $self->cache_ttl,
    code        => sub ($resource) { $resource->$code($args) },
    description => $self->description,
    meta        => $self->meta,
    mime_type   => $self->mime_type // 'text/plain',
    name        => $self->name,
    scopes      => $self->scopes,
    uri         => $uri
  );
}

sub new ($class, @args) {
  my $self = $class->SUPER::new(@args);

  # Unsupported templates should be noticed right away, and not by the first client
  $self->_pattern;
  return $self;
}

sub _pattern ($self) {
  my $template = $self->uri_template;
  my $pattern  = $self->{pattern};
  return $pattern if $pattern && $pattern->template eq $template;
  return $self->{pattern} = MCP::URITemplate->new($template);
}

1;

=encoding utf8

=head1 NAME

MCP::ResourceTemplate - Resource template container

=head1 SYNOPSIS

  use MCP::ResourceTemplate;

  my $template = MCP::ResourceTemplate->new(
    uri_template => 'user://{name}/profile',
    code         => sub ($resource, $args) {
      return "Profile of $args->{name}";
    }
  );
  my $resource = $template->match('user://sri/profile');

=head1 DESCRIPTION

L<MCP::ResourceTemplate> is a container for parameterized resources.

=head1 ATTRIBUTES

L<MCP::ResourceTemplate> inherits all attributes from L<MCP::Primitive> and implements the following new ones.

=head2 annotations

  my $annotations = $template->annotations;
  $template       = $template->annotations({audience => ['user'], priority => 0.8});

Optional annotations for the resources matching this template.

=head2 code

  my $code  = $template->code;
  $template = $template->code(sub ($resource, $args) { ... });

Resource code, called with the L<MCP::Resource> object for the requested URI and a hash reference with the values
extracted from it. Returning C<undef> tells the client that the resource was not found.

Values are percent-decoded and can be anything the client wants, including C<../>, so never use them in a file system
path without checking them first.

=head2 description

  my $description = $template->description;
  $template       = $template->description('A brief description of the template');

Description of the template.

=head2 mime_type

  my $mime_type = $template->mime_type;
  $template     = $template->mime_type('text/plain');

MIME type of the resources matching this template, should only be set if it is the same for all of them.

=head2 name

  my $name  = $template->name;
  $template = $template->name('my_template');

Name of the template.

=head2 uri_template

  my $uri_template = $template->uri_template;
  $template        = $template->uri_template('file:///{+path}');

URI template, see L<MCP::URITemplate> for the supported expressions.

=head1 METHODS

L<MCP::ResourceTemplate> inherits all methods from L<MCP::Primitive> and implements the following new ones.

=head2 entry

  my $entry = $template->entry;

The entry for this template in the C<resources/templates/list> result.

=head2 match

  my $resource = $template->match('file:///path/to/resource.txt');

Returns a new L<MCP::Resource> object for the given URI, or C<undef> if it does not match L</"uri_template">.

=head2 new

  my $template = MCP::ResourceTemplate->new;
  my $template = MCP::ResourceTemplate->new(uri_template => 'file:///{path}');
  my $template = MCP::ResourceTemplate->new({uri_template => 'file:///{path}'});

Construct a new L<MCP::ResourceTemplate> object, and check that L</"uri_template"> is supported.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
