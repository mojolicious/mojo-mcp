package MCP::Server::Extension::Apps;
use Mojo::Base 'MCP::Server::Extension', -signatures;

use Carp qw(croak);

use constant {IDENTIFIER => 'io.modelcontextprotocol/ui', MIME_TYPE => 'text/html;profile=mcp-app'};

sub is_supported ($self, $context) {
  my $settings = $context->client_capabilities;
  for my $key ('extensions', IDENTIFIER, 'mimeTypes') {
    return 0 unless ref $settings eq 'HASH';
    $settings = $settings->{$key};
  }
  return ref $settings eq 'ARRAY' && (grep { ($_ // '') eq MIME_TYPE } @$settings) ? 1 : 0;
}

sub register ($self) { $self->server->extensions->{+IDENTIFIER} //= {} }

sub resource ($self, %args) {
  my $uri = $args{uri} // '';
  croak qq{Address "$uri" does not start with ui://} unless $uri =~ m!^ui://.!;
  return $self->server->resource(_meta(%args), mime_type => MIME_TYPE);
}

sub tool ($self, %args) {
  my $uri    = ($args{ui} // {})->{resourceUri};
  my $server = $self->server;
  croak qq{Resource "$uri" does not exist} if defined $uri && !grep { $_->uri eq $uri } @{$server->resources};
  return $server->tool(_meta(%args));
}

sub _meta (%args) {
  return %args unless my $ui = delete $args{ui};
  return %args, meta => {%{$args{meta} // {}}, ui => $ui};
}

1;

=encoding utf8

=head1 NAME

MCP::Server::Extension::Apps - Apps extension

=head1 SYNOPSIS

  my $apps = $server->extension('Apps');

  $apps->resource(
    uri  => 'ui://clock',
    code => sub ($resource) {
      return '<!DOCTYPE html>...';
    }
  );

  $apps->tool(
    name => 'clock',
    ui   => {resourceUri => 'ui://clock'},
    code => sub ($tool, $args) {
      return 'It is ' . localtime;
    }
  );

=head1 DESCRIPTION

L<MCP::Server::Extension::Apps> gives tools a user interface, with the L<Apps
extension|https://modelcontextprotocol.io/extensions/apps/overview> of the Model Context Protocol. An app is a web page
that the client shows in a sandboxed iframe, together with the result of the tool.

The page talks to the client and never to your server, so there are no additional protocol methods. See C<examples/> for
a complete app.

Note that this module is B<EXPERIMENTAL> and might change without warning!

=head1 ATTRIBUTES

L<MCP::Server::Extension::Apps> inherits all attributes from L<MCP::Server::Extension>.

=head1 METHODS

L<MCP::Server::Extension::Apps> inherits all methods from L<MCP::Server::Extension> and implements the following new
ones.

=head2 is_supported

  my $bool = $apps->is_supported($tool->context);

Returns true if the client that made the current request can show apps. All others only get to see the result of the
tool, so that always has to make sense on its own.

=head2 register

  $apps->register;

Advertise the extension to clients.

=head2 resource

  my $resource = $apps->resource(uri => 'ui://clock', code => sub ($resource) {...});
  my $resource = $apps->resource(uri => 'ui://clock', ui => {prefersBorder => \1}, code => sub ($resource) {...});

Register the page of an app with the server. Takes the same arguments as L<MCP::Server/"resource">, but the URI has to
start with C<ui://>, and the MIME type is always C<text/html;profile=mcp-app>.

The page cannot load anything from other servers, or use devices like the camera, unless you ask for it with the
optional C<ui> argument. It is passed on to the client unchanged, and the specification currently has these fields.

=over 2

=item csp

  csp => {connectDomains => ['https://api.example.com'], resourceDomains => ['https://cdn.example.com']}

Origins the page needs access to, with the fields C<baseUriDomains>, C<connectDomains>, C<frameDomains>, and
C<resourceDomains>.

=item domain

  domain => 'a904794854a047f6.example.com'

Dedicated origin for the page, in a format that depends on the client.

=item permissions

  permissions => {clipboardWrite => {}}

Permissions the page would like to have, with the fields C<camera>, C<clipboardWrite>, C<geolocation>, and
C<microphone>.

=item prefersBorder

  prefersBorder => \1

If the client should draw a border around the page.

=back

=head2 tool

  my $tool = $apps->tool(name => 'clock', ui => {resourceUri => 'ui://clock'}, code => sub ($tool, $args) {...});

Register a tool with the server. Takes the same arguments as L<MCP::Server/"tool">, and an additional C<ui> argument
that is passed on to the client unchanged. The specification currently has these fields.

=over 2

=item resourceUri

  resourceUri => 'ui://clock'

URI of the page to show, which has to be registered with L</"resource"> first.

=item visibility

  visibility => ['app']

Who the tool is meant for, C<model> and C<app> by default. It is up to the client to respect this, so use
L<MCP::Primitive/"scopes"> for tools that need protection.

=back

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
