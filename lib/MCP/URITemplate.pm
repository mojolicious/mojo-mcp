package MCP::URITemplate;
use Mojo::Base -base, -signatures;

use Carp       qw(croak);
use Mojo::Util qw(decode encode url_unescape);

# First character, separator, and if values are named (RFC 6570, Appendix A)
use constant OPERATORS => {
  ''  => ['',  ','],
  '+' => ['',  ','],
  '#' => ['#', ','],
  '.' => ['.', '.'],
  '/' => ['/', '/'],
  ';' => [';', ';', 1],
  '?' => ['?', '&', 1],
  '&' => ['&', '&', 1]
};

has 'template';

sub match ($self, $uri) {
  return undef unless my @values = $uri =~ $self->{regex};

  my %args;
  for my $capture (@{$self->{captures}}) {
    next unless defined(my $value = shift @values);
    my @pairs = ref $capture ? map { [split /=/, $_, 2] } split($capture, $value) : [$capture, $value];
    for my $pair (@pairs) {
      my ($name, $escaped) = @$pair;
      return undef unless defined($args{$name} = decode 'UTF-8', url_unescape(encode 'UTF-8', $escaped // ''));
    }
  }
  return \%args;
}

sub new ($class, $template = '') { return $class->SUPER::new->parse($template) }

sub parse ($self, $template) {
  my ($regex, @captures) = ('');
  for my $part (split /(\{[^}]*\})/, $template) {
    if ($part !~ /[{}]/) {
      $regex .= quotemeta $part;
      next;
    }
    croak qq{Unsupported URI template expression "$part"} unless $part =~ m!^\{([+#./;?&]?)([\w.]+(?:,[\w.]+)*)\}\z!;
    my ($operator, @names) = ($1, split /,/, $2);
    my ($first, $separator, $named) = @{OPERATORS->{$operator}};
    ($first, $separator) = (quotemeta $first, quotemeta $separator);

    # Named values are optional
    if ($named) {
      my $name  = join '|', map {quotemeta} @names;
      my $value = $operator eq ';' ? '[^/?#;]*' : '[^#&]*';
      my $pair  = "(?:$name)(?:=$value)?";
      $regex .= "(?:$first($pair(?:$separator$pair)*))?";
      push @captures, qr/$separator/;
    }
    else {
      my $excluded = ($operator =~ /[+#]/ ? '' : '/?#') . (@names > 1 ? $separator : '');
      my $value    = $excluded eq '' ? '(.+)' : "([^$excluded]+)";
      $regex .= $first . join($separator, ($value) x @names);
      push @captures, @names;
    }
  }
  @$self{qw(captures regex)} = (\@captures, qr/^$regex\z/s);
  return $self->template($template);
}

1;

=encoding utf8

=head1 NAME

MCP::URITemplate - URI template

=head1 SYNOPSIS

  use MCP::URITemplate;

  my $template = MCP::URITemplate->new('db://{table}{?limit,offset}');

  # {table => 'users', limit => 10}
  my $args = $template->match('db://users?limit=10');

=head1 DESCRIPTION

L<MCP::URITemplate> extracts values from URIs with templates according to
L<RFC 6570|https://tools.ietf.org/html/rfc6570>. All expressions up to level 3 are supported, the modifiers of level 4
(C<{name:3}> and C<{name*}>) are not.

  {name}      Everything except for the characters "/", "?", and "#"
  {+name}     Everything
  {#name}     Fragment, starting with "#"
  {.name}     Label, starting with "."
  {/name}     Path segment, starting with "/"
  {;x,y}      Path parameters, like ";x=1;y=2"
  {?x,y}      Query, like "?x=1&y=2"
  {&x,y}      More query parameters, like "&x=1&y=2"

Path and query parameters are optional and can be in any order, so your code has to handle missing values. URIs with
parameters that are not part of the template do not match.

=head1 ATTRIBUTES

L<MCP::URITemplate> implements the following attributes.

=head2 template

  my $str = $template->template;

The template that has been parsed, use L</"parse"> to change it.

=head1 METHODS

L<MCP::URITemplate> inherits all methods from L<Mojo::Base> and implements the following new ones.

=head2 match

  my $args = $template->match('file:///path/to/resource.txt');

Returns a hash reference with the percent-decoded values extracted from the URI, or C<undef> if it does not match.

=head2 new

  my $template = MCP::URITemplate->new;
  my $template = MCP::URITemplate->new('file:///{+path}');

Construct a new L<MCP::URITemplate> object and L</"parse"> the template.

=head2 parse

  $template = $template->parse('file:///{+path}');

Parse a template, throws an exception if it contains an unsupported expression.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
