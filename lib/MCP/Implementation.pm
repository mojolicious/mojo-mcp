package MCP::Implementation;
use Mojo::Base 'Mojo::EventEmitter', -signatures;

has 'description';
has icons => sub { [] };
has name  => 'PerlImplementation';
has 'title';
has version => '1.0.0';
has 'website_url';

sub implementation ($self) {
  my $info     = {name => $self->name, version => $self->version};
  my %optional = (description => $self->description, title => $self->title, websiteUrl => $self->website_url);
  for my $key (keys %optional) { $info->{$key} = $optional{$key} if defined $optional{$key} }
  $info->{icons} = $self->icons if @{$self->icons};
  return $info;
}

1;

=encoding utf8

=head1 NAME

MCP::Implementation - Base class for clients and servers

=head1 SYNOPSIS

  package MyPeer;
  use Mojo::Base 'MCP::Implementation';

  has name => 'MyPeer';

=head1 DESCRIPTION

L<MCP::Implementation> is a base class for L<MCP::Client> and L<MCP::Server>, with the information they use to
introduce themselves to each other. It is meant for display, logging, and debugging, and is not verified by the
protocol.

=head1 EVENTS

L<MCP::Implementation> inherits all events from L<Mojo::EventEmitter>.

=head1 ATTRIBUTES

L<MCP::Implementation> implements the following attributes.

=head2 description

  my $description = $impl->description;
  $impl           = $impl->description('Access to the Perl documentation');

Description of what this implementation does, defaults to C<undef>.

=head2 icons

  my $icons = $impl->icons;
  $impl     = $impl->icons([{src => 'https://example.com/icon.png', mimeType => 'image/png', sizes => ['48x48']}]);

Icons that may be displayed for this implementation, as an array reference. Defaults to no icons. They are sent with
every message, so better use C<https> than large C<data> URLs.

=head2 name

  my $name = $impl->name;
  $impl    = $impl->name('MyPeer');

Name of the implementation, defaults to C<PerlImplementation>.

=head2 title

  my $title = $impl->title;
  $impl     = $impl->title('Perl Documentation');

Name to display to humans, defaults to C<undef>.

=head2 version

  my $version = $impl->version;
  $impl       = $impl->version('1.0.0');

Version of the implementation, defaults to C<1.0.0>.

=head2 website_url

  my $url = $impl->website_url;
  $impl   = $impl->website_url('https://example.com');

URL of a website for this implementation, defaults to C<undef>.

=head1 METHODS

L<MCP::Implementation> inherits all methods from L<Mojo::EventEmitter> and implements the following new ones.

=head2 implementation

  my $info = $impl->implementation;

All of the information above in the format used by the protocol, without values that have not been set.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
