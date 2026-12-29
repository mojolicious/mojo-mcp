package MCP::ResourceTemplate;
use Mojo::Base 'MCP::Primitive', -signatures;

use Carp qw(croak);
use MCP::Resource;
use Mojo::Util qw(decode encode url_unescape);

has annotations => sub { {} };
has code        => sub { die 'Resource template code not implemented' };
has description => 'Generic MCP resource template';
has 'mime_type';
has name         => 'resource_template';
has uri_template => 'file:///{path}';

sub match ($self, $uri) {
  my $pattern = $self->{pattern} //= _pattern($self->uri_template);
  return undef unless my @values = $uri =~ $pattern->{regex};

  my %args;
  for my $name (@{$pattern->{names}}) {
    return undef unless defined($args{$name} = decode 'UTF-8', url_unescape(encode 'UTF-8', shift @values));
  }

  my $code = $self->code;
  return MCP::Resource->new(
    cache_scope => $self->cache_scope,
    cache_ttl   => $self->cache_ttl,
    code        => sub ($resource) { $resource->$code(\%args) },
    description => $self->description,
    mime_type   => $self->mime_type // 'text/plain',
    name        => $self->name,
    scopes      => $self->scopes,
    uri         => $uri
  );
}

sub _pattern ($template) {
  my ($regex, @names) = ('');
  for my $part (split /(\{[^}]*\})/, $template) {
    if ($part !~ /^\{/) {
      $regex .= quotemeta $part;
      next;
    }
    croak qq{Unsupported URI template expression "$part"} unless $part =~ /^\{(\+?)([\w.]+)\}\z/;
    push @names, $2;
    $regex .= $1 ? '(.+)' : '([^/?#]+)';
  }
  return {names => \@names, regex => qr/^$regex\z/s};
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

URI template according to L<RFC 6570|https://tools.ietf.org/html/rfc6570>. Supported are the expressions C<{name}>,
which matches everything except for the characters C</>, C<?>, and C<#>, and C<{+name}>, which matches those too. Any
other expression is an error.

=head1 METHODS

L<MCP::ResourceTemplate> inherits all methods from L<MCP::Primitive> and implements the following new ones.

=head2 match

  my $resource = $template->match('file:///path/to/resource.txt');

Returns a new L<MCP::Resource> object for the given URI, or C<undef> if it does not match L</"uri_template">.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
