<?php

namespace App\Doctor;

use Illuminate\Config\Repository;
use Illuminate\Support\ConfigurationUrlParser;
use Illuminate\Support\Facades\Mail;
use Symfony\Component\Mailer\Exception\TransportExceptionInterface;
use Symfony\Component\Mailer\Transport\Smtp\SmtpTransport;
use UnexpectedValueException;

/**
 * Opens an SMTP connection exactly as the app's mailer does and asks whether the server takes mail from a
 * sender, without sending any. A seam so tests need no real server.
 */
class SmtpProbe
{
    /** The server the app sends through, as host:port. */
    public function server(): string
    {
        $config = new Repository($this->config());

        return $config->string('host').':'.$config->integer('port');
    }

    /** @return string|null why the server does not take mail from $sender, on one line, or null when it does */
    public function refusal(string $sender, float $timeout = 3.0): ?string
    {
        $transport = Mail::createSymfonyTransport(['timeout' => $timeout] + $this->config());
        if (! $transport instanceof SmtpTransport) {
            throw new UnexpectedValueException('The smtp mailer does not use SMTP.');
        }

        try {
            $transport->start();
            $transport->executeCommand("MAIL FROM:<{$sender}>\r\n", [250]);
            $transport->executeCommand("RSET\r\n", [250]);
        } catch (TransportExceptionInterface $e) {
            return trim((string) preg_replace('/\s+/', ' ', $e->getMessage()));
        } finally {
            $transport->stop();
        }

        return null;
    }

    /** @return array<string, mixed> the smtp mailer's settings, with MAIL_URL's parts applied as MailManager::getConfig() does */
    private function config(): array
    {
        $config = array_filter(config()->array('mail.mailers.smtp'), is_string(...), ARRAY_FILTER_USE_KEY);

        if (isset($config['url'])) {
            $config = (new ConfigurationUrlParser)->parseConfiguration($config);
            // The URL's scheme names the transport; anything but smtp:// cannot send.
            $config = ['transport' => $config['driver'] ?? null] + $config;
        }

        return $config;
    }
}
