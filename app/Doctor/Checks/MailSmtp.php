<?php

namespace App\Doctor\Checks;

use App\Doctor\BaseCheck;
use App\Doctor\CheckResult;
use App\Doctor\SmtpProbe;
use App\Doctor\Status;
use Symfony\Component\Mime\Address;
use Symfony\Component\Mime\Exception\RfcComplianceException;

/** The SMTP server the app sends through (the local Postfix) takes mail from the app's sender. No message is sent. */
final class MailSmtp extends BaseCheck
{
    public function __construct(private readonly SmtpProbe $probe) {}

    public function id(): string
    {
        return 'mail.smtp';
    }

    public function title(): string
    {
        return 'SMTP server for outgoing mail';
    }

    public function isServerCheck(): bool
    {
        return true;
    }

    public function run(): CheckResult
    {
        $configured = config()->string('emailsquire.mail_from');
        try {
            $address = new Address($configured);
        } catch (RfcComplianceException) {
            $address = null;
        }
        // Symfony's Envelope refuses a sender with a non-ASCII local part, whatever the server supports.
        if ($address === null || $address->hasUnicodeLocalpart()) {
            return $this->result(Status::Fail, "EMAILSQUIRE_MAIL_FROM is not an address EmailSquire can send from: “{$configured}”");
        }

        $sender = $address->getEncodedAddress();
        $server = $this->probe->server();
        $refusal = $this->probe->refusal($sender);

        return $refusal === null
            ? $this->result(Status::Ok, "{$server} accepts mail from {$sender}")
            : $this->result(Status::Fail, "{$server} does not accept EmailSquire's mail: {$refusal}");
    }
}
