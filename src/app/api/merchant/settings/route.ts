import { NextRequest, NextResponse } from 'next/server';
import { prisma } from '@/lib/db';
import { requireMerchant, setAuthCookie, signToken } from '@/lib/auth';
import { storeSettingsSchema } from '@/lib/validations';
import { isValidSlug } from '@/lib/reserved-slugs';

export const dynamic = 'force-dynamic';

export async function GET() {
  try {
    const { businessId } = await requireMerchant();

    const business = await prisma.business.findUnique({
      where: { id: businessId },
      include: {
        category: true,
        owner: {
          select: {
            email: true,
          },
        },
        operatingHours: {
          orderBy: { dayOfWeek: 'asc' },
        },
      },
    });

    if (!business) {
      return NextResponse.json({ error: 'Business not found' }, { status: 404 });
    }

    const { owner, ...businessData } = business;

    return NextResponse.json({
      business: businessData,
      loginEmail: owner?.email || '',
    });
  } catch (err: unknown) {
    console.error('Settings fetch error:', err);
    return NextResponse.json({ error: 'Failed to fetch settings' }, { status: 403 });
  }
}

export async function PATCH(req: NextRequest) {
  try {
    const { user, businessId, status } = await requireMerchant();
    const body = await req.json();

    const parsed = storeSettingsSchema.safeParse(body);
    if (!parsed.success) {
      return NextResponse.json(
        {
          error: parsed.error.issues[0]?.message || 'Invalid settings input',
          details: parsed.error.format(),
        },
        { status: 400 }
      );
    }

    const current = await prisma.business.findUnique({
      where: { id: businessId },
    });

    if (!current) {
      return NextResponse.json({ error: 'Business not found' }, { status: 404 });
    }

    const {
      name,
      slug,
      description,
      phone,
      email,
      addressLine1,
      addressLine2,
      city,
      state,
      pincode,
      isOpenManually,
      stockDisplayMode,
      pickupInstructions,
      estimatedPrepTimeMinutes,
      upiId,
      upiName,
      enableUpiQr,
    } = parsed.data;

    // Check slug uniqueness if changed
    const targetSlug = slug.toLowerCase();
    if (targetSlug !== current.slug) {
      const slugCheck = isValidSlug(targetSlug);
      if (!slugCheck.valid) {
        return NextResponse.json({ error: slugCheck.error }, { status: 400 });
      }

      const existing = await prisma.business.findUnique({
        where: { slug: targetSlug },
      });

      if (existing && existing.id !== businessId) {
        return NextResponse.json(
          { error: `The storefront route "zyven.me/${targetSlug}" is already taken by another store.` },
          { status: 409 }
        );
      }
    }

    const normalizedEmail = email && email.trim() ? email.trim().toLowerCase() : null;

    const { updatedBusiness, updatedOwner, emailChanged } = await prisma.$transaction(async (tx) => {
      const owner = await tx.user.findUnique({
        where: { id: current.ownerId },
        select: {
          id: true,
          email: true,
          phone: true,
          role: true,
          fullName: true,
        },
      });

      let didChangeEmail = false;
      let latestOwner = owner;

      if (normalizedEmail && owner && normalizedEmail !== (owner.email || '').toLowerCase()) {
        const conflict = await tx.user.findUnique({
          where: { email: normalizedEmail },
          select: { id: true },
        });
        if (conflict && conflict.id !== owner.id) {
          throw new Error('EMAIL_ALREADY_IN_USE');
        }

        latestOwner = await tx.user.update({
          where: { id: owner.id },
          data: { email: normalizedEmail },
          select: {
            id: true,
            email: true,
            phone: true,
            role: true,
            fullName: true,
          },
        });
        didChangeEmail = true;

        await tx.auditLog.create({
          data: {
            actorId: user.userId,
            businessId,
            action: 'MERCHANT_LOGIN_EMAIL_UPDATED',
            entityType: 'USER',
            entityId: owner.id,
            metadataJson: {
              oldEmail: owner.email,
              newEmail: normalizedEmail,
            },
          },
        });
      }

      const updated = await tx.business.update({
        where: { id: businessId },
        data: {
          name,
          slug: targetSlug,
          description: description || null,
          phone,
          email: normalizedEmail,
          addressLine1,
          addressLine2: addressLine2 || null,
          city,
          state,
          pincode,
          isOpenManually,
          stockDisplayMode,
          pickupInstructions: pickupInstructions || null,
          estimatedPrepTimeMinutes,
          upiId: upiId ? upiId.trim() : null,
          upiName: upiName ? upiName.trim() : null,
          enableUpiQr: enableUpiQr ?? true,
        },
      });

      return {
        updatedBusiness: updated,
        updatedOwner: latestOwner,
        emailChanged: didChangeEmail,
      };
    });

    if (emailChanged && updatedOwner && user.userId === updatedOwner.id) {
      const refreshedToken = signToken({
        userId: updatedOwner.id,
        email: updatedOwner.email,
        phone: updatedOwner.phone,
        role: updatedOwner.role,
        fullName: updatedOwner.fullName,
        merchantStatus: status,
      });
      await setAuthCookie(refreshedToken);
    }

    return NextResponse.json({
      success: true,
      message: emailChanged
        ? `Store settings updated and login email changed to ${updatedOwner?.email}.`
        : 'Store settings updated successfully',
      emailChanged,
      loginEmail: updatedOwner?.email || '',
      business: updatedBusiness,
    });
  } catch (err: unknown) {
    if (err instanceof Error && err.message === 'EMAIL_ALREADY_IN_USE') {
      return NextResponse.json(
        { error: 'An account with this email address already exists.' },
        { status: 409 }
      );
    }
    console.error('Settings update error:', err);
    return NextResponse.json({ error: 'Failed to update settings' }, { status: 400 });
  }
}
